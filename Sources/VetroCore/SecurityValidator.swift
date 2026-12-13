import Darwin
import Foundation
import Virtualization

/// Security and input validation for VM configs, host paths, and resources.
public enum SecurityValidator: Sendable {
  public static let maxVMNameLength = 64
  public static let minDiskSizeGiB = 4
  public static let maxDiskSizeGiB = 2_048
  public static let minDisplayWidth = 640
  public static let maxDisplayWidth = 7_680
  public static let minDisplayHeight = 480
  public static let maxDisplayHeight = 4_320

  private static let blockedAbsolutePaths = [
    "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/dev",
    "/etc", "/Volumes", "/private/etc", "/private/var/db", "/private/var/log",
    "/private/var/root", "/private/var/run", "/private/var/vm",
  ]

  private static let sharedBlockedHomeRelativePaths = [
    ".ssh", ".gnupg", ".aws", ".kube", ".docker", ".config", ".netrc",
    ".vetro", "Library",
  ]

  private static let isoBlockedHomeRelativePaths = [
    ".ssh", ".gnupg", ".aws", ".kube", ".docker", ".config", ".netrc",
    "Library",
  ]

  private static let cachedHome = canonicalizeBestEffort(NSHomeDirectory())
  private static let cachedSharedBlockedPaths = blockedPaths(
    home: cachedHome,
    relative: sharedBlockedHomeRelativePaths
  )
  private static let cachedISOBlockedPaths = blockedPaths(
    home: cachedHome,
    relative: isoBlockedHomeRelativePaths
  )

  /// Validates and trims a VM display name.
  @discardableResult
  public static func validateVMName(_ name: String) throws -> String {
    let trimmed = try checkSafeLabel(
      name, kind: "VM name", max: maxVMNameLength)
    if trimmed == "." || trimmed == ".." || trimmed.contains("..") {
      throw VetroError.validation("VM name cannot contain path traversal")
    }
    return trimmed
  }

  /// Validates and trims a single-glyph emoji badge.
  @discardableResult
  public static func validateEmoji(_ emoji: String) throws -> String {
    let trimmed = try checkSafeLabel(emoji, kind: "emoji", max: 1)
    guard trimmed.unicodeScalars.count <= 8 else {
      throw VetroError.validation("emoji sequence too long")
    }
    return trimmed
  }

  /// Validates CPU, RAM, and disk size against host and framework bounds.
  public static func validateResourceLimits(
    cpuCount: Int,
    memoryGiB: Int,
    diskSizeGiB: Int
  ) throws {
    let minCPU = VZVirtualMachineConfiguration.minimumAllowedCPUCount
    let maxCPU = VZVirtualMachineConfiguration.maximumAllowedCPUCount
    guard (minCPU...maxCPU).contains(cpuCount) else {
      throw VetroError.validation(
        "CPU count \(cpuCount) outside \(minCPU)...\(maxCPU)"
      )
    }

    guard memoryGiB >= 1 else {
      throw VetroError.validation("memory must be at least 1 GiB")
    }
    let (bytes, overflow) = UInt64(memoryGiB).multipliedReportingOverflow(
      by: bytesPerGiB
    )
    let minMem = VZVirtualMachineConfiguration.minimumAllowedMemorySize
    let maxMem = min(
      VZVirtualMachineConfiguration.maximumAllowedMemorySize,
      ProcessInfo.processInfo.physicalMemory
    )
    guard !overflow, bytes >= minMem, bytes <= maxMem else {
      let maxGiB = Int(maxMem / bytesPerGiB)
      throw VetroError.validation(
        "memory \(memoryGiB) GiB outside 1...\(maxGiB) GiB"
      )
    }

    guard (minDiskSizeGiB...maxDiskSizeGiB).contains(diskSizeGiB) else {
      throw VetroError.validation(
        "disk size \(diskSizeGiB) GiB outside \(minDiskSizeGiB)...\(maxDiskSizeGiB)"
      )
    }
  }

  /// Validates display scanout pixel dimensions.
  public static func validateDisplaySize(width: Int, height: Int) throws {
    guard (minDisplayWidth...maxDisplayWidth).contains(width) else {
      throw VetroError.validation(
        "display width \(width) outside \(minDisplayWidth)...\(maxDisplayWidth)"
      )
    }
    guard (minDisplayHeight...maxDisplayHeight).contains(height) else {
      throw VetroError.validation(
        "display height \(height) outside \(minDisplayHeight)...\(maxDisplayHeight)"
      )
    }
  }

  /// Validates a VirtioFS subdirectory mount tag.
  @discardableResult
  public static func validateMountTag(_ tag: String) throws -> String {
    let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (1...32).contains(trimmed.count),
      let first = trimmed.first,
      first.isASCII && (first.isLetter || first.isNumber),
      trimmed.allSatisfy({
        $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
      })
    else {
      throw VetroError.validation(
        "mount tag must be 1...32 ASCII letters, digits, '-' or '_'"
      )
    }
    do {
      try VZMultipleDirectoryShare.validateName(trimmed)
    } catch {
      throw VetroError.validation(error.localizedDescription)
    }
    return trimmed
  }

  /// Derives a unique, validated VirtioFS mount tag for `url` avoiding
  /// case-insensitive collisions with `existing`.
  public static func uniqueMountTag(
    for url: URL,
    existing: Set<String>
  ) throws -> String {
    let raw = url.lastPathComponent.map { ch -> Character in
      ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
        ? ch : "-"
    }
    var base = String(raw).trimmingCharacters(
      in: CharacterSet(charactersIn: "-_"))
    while let first = base.first, !(first.isLetter || first.isNumber) {
      base.removeFirst()
    }
    if base.isEmpty { base = "shared" }
    base = String(base.prefix(32))

    let existingLower = Set(existing.map { $0.lowercased() })
    if !existingLower.contains(base.lowercased()) {
      return try validateMountTag(base)
    }
    var suffix = 2
    while true {
      let tagSuffix = "-\(suffix)"
      let candidate = String(base.prefix(32 - tagSuffix.count)) + tagSuffix
      if !existingLower.contains(candidate.lowercased()) {
        return try validateMountTag(candidate)
      }
      suffix += 1
    }
  }

  /// Canonicalizes and validates a host shared folder path against traversal,
  /// symlinks, non-directories, and sensitive host paths.
  public static func validateSharedFolderPath(_ rawPath: String) throws -> URL {
    try checkRawPathSyntax(rawPath)

    // Strip trailing slashes before lstat so symlinks like "/tmp/link/" are
    // not dereferenced by POSIX lstat.
    var statPath = rawPath
    while statPath.count > 1 && statPath.hasSuffix("/") {
      statPath.removeLast()
    }

    var linkStat = stat()
    guard lstat(statPath, &linkStat) == 0 else {
      throw VetroError.validation("shared folder does not exist")
    }
    guard (linkStat.st_mode & S_IFMT) != S_IFLNK else {
      throw VetroError.validation("symbolic links cannot be shared directly")
    }

    let canonical = try resolveRealPath(statPath)
    var targetStat = stat()
    guard stat(canonical, &targetStat) == 0,
      (targetStat.st_mode & S_IFMT) == S_IFDIR
    else {
      throw VetroError.validation("shared folder path must be a directory")
    }

    try enforcePathDenylist(canonical)
    return URL(fileURLWithPath: canonical, isDirectory: true)
  }

  /// Canonicalizes and validates an installer ISO / disk image path.
  public static func validateISOPath(_ rawPath: String) throws -> URL {
    try checkRawPathSyntax(rawPath)
    let canonical = try resolveRealPath(rawPath)

    var info = stat()
    guard stat(canonical, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      throw VetroError.validation("ISO path must be an existing regular file")
    }
    guard access(canonical, R_OK) == 0 else {
      throw VetroError.validation("ISO file is not readable")
    }

    let url = URL(fileURLWithPath: canonical, isDirectory: false)
    guard ["iso", "img"].contains(url.pathExtension.lowercased()) else {
      throw VetroError.validation("file must have .iso or .img extension")
    }
    try enforceISOPathDenylist(canonical)
    try ISOInspector.validateArchitecture(at: url)
    return url
  }

  /// Validates a MAC address string using Virtualization's parser.
  @discardableResult
  public static func validateMACAddress(_ mac: String) throws -> VZMACAddress {
    guard let parsed = VZMACAddress(string: mac) else {
      throw VetroError.validation("Invalid MAC address: \(mac)")
    }
    return parsed
  }

  /// Validates an entire VM configuration.
  public static func validateConfig(
    _ config: VMConfig,
    validateISO: Bool = false
  ) throws {
    try validateVMName(config.name)
    try validateEmoji(config.emoji)
    try validateResourceLimits(
      cpuCount: config.cpuCount,
      memoryGiB: config.memoryGiB,
      diskSizeGiB: config.diskSizeGiB
    )
    try validateDisplaySize(
      width: config.displayWidth,
      height: config.displayHeight
    )
    if let mac = config.macAddress { try validateMACAddress(mac) }
    if validateISO, let isoPath = config.isoPath {
      _ = try validateISOPath(isoPath)
    }

    var seenTags: Set<String> = []
    for folder in config.security.sharedFolders {
      let tag = try validateMountTag(folder.mountTag)
      guard seenTags.insert(tag.lowercased()).inserted else {
        throw VetroError.validation("Duplicate shared folder mount tag: \(tag)")
      }
      _ = try validateSharedFolderPath(folder.hostPath)
    }
  }

  // MARK: - Private helpers

  private static func checkSafeLabel(
    _ value: String,
    kind: String,
    max: Int
  ) throws -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= max else {
      throw VetroError.validation("Invalid \(kind) length")
    }
    for scalar in trimmed.unicodeScalars {
      if CharacterSet.controlCharacters.contains(scalar) || scalar.value == 0
        || scalar == "/" || scalar == "\\"
      {
        throw VetroError.validation("\(kind) contains disallowed characters")
      }
    }
    return trimmed
  }

  private static func checkRawPathSyntax(_ rawPath: String) throws {
    guard !rawPath.isEmpty, !rawPath.utf8.contains(0), rawPath.hasPrefix("/"),
      !rawPath.split(separator: "/").contains("..")
    else {
      throw VetroError.validation("path must be absolute without '..' or NUL")
    }
  }

  private static func resolveRealPath(_ rawPath: String) throws -> String {
    guard let resolved = realpath(rawPath, nil) else {
      throw VetroError.validation(
        "could not resolve path (\(POSIXIO.errorString()))"
      )
    }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private static func blockedPaths(
    home: String,
    relative: [String]
  ) -> [String] {
    blockedAbsolutePaths
      + relative.map {
        canonicalizeBestEffort((home as NSString).appendingPathComponent($0))
      }
  }

  private static func checkSensitivePaths(
    _ canonical: String,
    blocked: [String],
    match: (String, String) -> Bool
  ) throws {
    if blocked.contains(where: { match(canonical, $0) }) {
      throw VetroError.validation("Blocked sensitive host path: \(canonical)")
    }
  }

  internal static func enforcePathDenylist(
    _ canonical: String,
    home: String = cachedHome
  ) throws {
    let resolvedHome =
      home == cachedHome ? cachedHome : canonicalizeBestEffort(home)
    if canonical == "/" || canonical.lowercased() == resolvedHome.lowercased() {
      throw VetroError.validation("Blocked sensitive host path: \(canonical)")
    }
    let blocked =
      resolvedHome == cachedHome
      ? cachedSharedBlockedPaths
      : blockedPaths(
        home: resolvedHome,
        relative: sharedBlockedHomeRelativePaths
      )
    try checkSensitivePaths(
      canonical,
      blocked: blocked,
      match: overlapsSensitivePath
    )

    let defaultData = canonicalizeBestEffort(VMStore.defaultBaseDirectory.path)
    if canonical.split(separator: "/").contains(where: {
      $0.lowercased() == ".vetro"
    }) || overlapsSensitivePath(canonical, with: defaultData) {
      throw VetroError.validation("Blocked sensitive host path: \(canonical)")
    }
  }

  /// Blocks attaching another VM's disk or sensitive host files as an ISO
  /// while keeping `.vetro/isos/` (including `~/.vetro/isos/`) allowed.
  internal static func enforceISOPathDenylist(
    _ canonical: String,
    home: String = cachedHome
  ) throws {
    let resolvedHome =
      home == cachedHome ? cachedHome : canonicalizeBestEffort(home)
    let blocked =
      resolvedHome == cachedHome
      ? cachedISOBlockedPaths
      : blockedPaths(home: resolvedHome, relative: isoBlockedHomeRelativePaths)
    try checkSensitivePaths(
      canonical,
      blocked: blocked,
      match: isSameOrSubpath
    )

    let defaultVMs = canonicalizeBestEffort(
      VMStore.defaultBaseDirectory.appending(path: "vms").path
    )
    let comps = canonical.split(separator: "/").map { $0.lowercased() }
    let inVetroVMs = zip(comps, comps.dropFirst()).contains {
      $0 == ".vetro" && $1 == "vms"
    }
    if isSameOrSubpath(canonical, of: defaultVMs) || inVetroVMs {
      throw VetroError.validation("Blocked sensitive host path: \(canonical)")
    }
  }

  private static func canonicalizeBestEffort(_ path: String) -> String {
    var url = URL(fileURLWithPath: path).standardizedFileURL
    var trailing: [String] = []
    while true {
      if let resolved = realpath(url.path, nil) {
        defer { free(resolved) }
        return trailing.reversed().reduce(
          URL(fileURLWithPath: String(cString: resolved))
        ) { $0.appending(path: $1) }.path
      }
      if url.path == "/" { return path }
      trailing.append(url.lastPathComponent)
      url.deleteLastPathComponent()
    }
  }

  private static func overlapsSensitivePath(
    _ a: String,
    with b: String
  ) -> Bool {
    isSameOrSubpath(a, of: b) || isSameOrSubpath(b, of: a)
  }

  private static func isSameOrSubpath(_ path: String, of root: String) -> Bool {
    let p = path.lowercased()
    let r = root.lowercased()
    return p == r || p.hasPrefix(r.hasSuffix("/") ? r : r + "/")
  }
}

// MARK: - ISO Architecture Inspector

/// Detected CPU architecture of an installer disk image.
public enum ISOArchitecture: String, Sendable, Equatable {
  case arm64, x64, x86, unknown
}

/// Minimal ISO 9660 Volume ID and filename architecture checker.
public enum ISOInspector: Sendable {
  private static let pvdOffset: off_t = 32_768
  private static let headerLength = 72
  private static let isoMagic: [UInt8] = [0x43, 0x44, 0x30, 0x30, 0x31]

  public static func detectArchitecture(at url: URL) -> ISOArchitecture {
    if let volumeID = readVolumeID(at: url),
      let arch = architectureHint(from: volumeID)
    {
      return arch
    }
    return architectureHint(
      from: url.deletingPathExtension().lastPathComponent
    ) ?? .unknown
  }

  public static func validateArchitecture(at url: URL) throws {
    let label: String
    switch detectArchitecture(at: url) {
    case .arm64, .unknown: return
    case .x64: label = "Intel/AMD (x86_64)"
    case .x86: label = "32-bit Intel/AMD (x86)"
    }
    throw VetroError.unsupportedArchitecture(
      "This image is built for \(label) computers. "
        + "Vetro runs 64-bit ARM (Apple Silicon) images — "
        + "please choose an ARM64 image instead."
    )
  }

  private static func readVolumeID(at url: URL) -> String? {
    let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      return nil
    }
    var header = [UInt8](repeating: 0, count: headerLength)
    let n = header.withUnsafeMutableBytes { buf -> Int in
      guard let base = buf.baseAddress else { return -1 }
      return pread(fd, base, headerLength, pvdOffset)
    }
    guard n == headerLength, header[0] == 1, Array(header[1..<6]) == isoMagic
    else { return nil }
    return String(bytes: header[40..<72], encoding: .ascii)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func architectureHint(from text: String) -> ISOArchitecture? {
    let normalized = text.lowercased()
      .replacingOccurrences(of: "x86_64", with: "x8664")
      .replacingOccurrences(of: "x86-64", with: "x8664")
    let tokens = Set(
      normalized.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        .map(String.init)
    )
    if !tokens.isDisjoint(with: ["arm64", "aarch64"]) { return .arm64 }
    if !tokens.isDisjoint(with: ["x8664", "amd64", "x64"]) { return .x64 }
    if !tokens.isDisjoint(with: ["i386", "i486", "i586", "i686", "ia32", "x86"])
    {
      return .x86
    }
    return nil
  }
}
