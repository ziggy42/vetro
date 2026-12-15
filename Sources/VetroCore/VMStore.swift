import Darwin
import Foundation
import OSLog
import Synchronization
import Virtualization

/// Exclusive advisory file lock (`fcntl(F_SETLK)`) protecting a VM across
/// processes, guarded by an in-process set so probing never opens/closes a
/// `.lock` descriptor held by the current process.
internal final class VMLock: @unchecked Sendable {
  private static let heldPaths = Mutex(Set<String>())

  private var fd: Int32
  private let key: String

  init(path: String, name: String = "The machine") throws {
    let lockKey = Self.canonicalLockPath(path)
    let opened: Int32 = try Self.heldPaths.withLock { paths in
      guard !paths.contains(lockKey) else {
        throw VetroError.inUse(name)
      }
      let fd = open(
        path,
        O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
        S_IRUSR | S_IWUSR
      )
      try POSIXIO.check(fd >= 0, "open VM lock")
      var ok = false
      defer { if !ok { Darwin.close(fd) } }
      try POSIXIO.check(fchmod(fd, S_IRUSR | S_IWUSR) == 0, "chmod lock 0600")
      var fl = flock()
      fl.l_type = Int16(F_WRLCK)
      fl.l_whence = Int16(SEEK_SET)
      if fcntl(fd, F_SETLK, &fl) != 0 {
        if errno == EACCES || errno == EAGAIN {
          throw VetroError.inUse(name)
        }
        try POSIXIO.check(false, "lock VM")
      }
      ok = true
      paths.insert(lockKey)
      return fd
    }
    self.fd = opened
    self.key = lockKey
  }

  func release() {
    Self.heldPaths.withLock { paths in
      guard fd >= 0 else { return }
      var fl = flock()
      fl.l_type = Int16(F_UNLCK)
      fl.l_whence = Int16(SEEK_SET)
      _ = fcntl(fd, F_SETLK, &fl)
      Darwin.close(fd)
      fd = -1
      paths.remove(key)
    }
  }

  /// Lock-free probe: `true` iff any process (this one included) holds the
  /// exclusive lock for `vmDirectory`.
  static func isLocked(for vmDirectory: URL) -> Bool {
    let path = vmDirectory.appending(
      path: ".lock",
      directoryHint: .notDirectory
    ).path
    let lockKey = canonicalLockPath(path)
    return heldPaths.withLock { paths in
      if paths.contains(lockKey) { return true }
      let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { return false }
      defer { Darwin.close(fd) }
      var fl = flock()
      fl.l_type = Int16(F_WRLCK)
      fl.l_whence = Int16(SEEK_SET)
      return fcntl(fd, F_GETLK, &fl) == 0 && fl.l_type != Int16(F_UNLCK)
    }
  }

  private static func canonicalLockPath(_ path: String) -> String {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let dirPath = url.deletingLastPathComponent().path
    if let resolvedDir = realpath(dirPath, nil) {
      defer { free(resolvedDir) }
      return URL(fileURLWithPath: String(cString: resolvedDir))
        .appending(path: url.lastPathComponent, directoryHint: .notDirectory)
        .path
    }
    return url.path
  }

  deinit { release() }
}

/// On-disk storage for Vetro VMs, configs, and sparse disks.
public final class VMStore: Sendable {
  public let baseDirectory: URL
  public let vmsDirectory: URL

  private static let maxConfigBytes = 1_048_576
  private static let logger = Logger(
    subsystem: "io.github.ziggy42.vetro",
    category: "store"
  )

  public static func makeEncoder(pretty: Bool = false) -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting =
      pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
    return encoder
  }

  public static func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  public static var defaultBaseDirectory: URL {
    resolveBaseDirectory(
      environment: ProcessInfo.processInfo.environment,
      homeDirectory: FileManager.default.homeDirectoryForCurrentUser
    )
  }

  /// Resolves the Vetro data directory:
  /// 1. `VETRO_DATA_DIR` environment override.
  /// 2. `~/.vetro` by default.
  internal static func resolveBaseDirectory(
    environment: [String: String],
    homeDirectory: URL
  ) -> URL {
    if let dir = environment["VETRO_DATA_DIR"], !dir.isEmpty {
      return URL(fileURLWithPath: dir, isDirectory: true)
    }
    return homeDirectory.appending(path: ".vetro", directoryHint: .isDirectory)
  }

  public init(baseDirectory: URL = VMStore.defaultBaseDirectory) {
    self.baseDirectory = baseDirectory
    self.vmsDirectory = baseDirectory.appending(
      path: "vms",
      directoryHint: .isDirectory
    )
  }

  public var socketURL: URL {
    baseDirectory.appending(path: "vetro.sock", directoryHint: .notDirectory)
  }

  @MainActor
  public static func resolveVM(
    identifier: String,
    in vms: [VMRuntime]
  ) throws -> VMRuntime {
    try resolve(
      identifier,
      in: vms,
      id: \.id,
      name: { $0.config.name },
      emoji: { $0.config.emoji }
    )
  }

  public static func resolveConfig(
    identifier: String,
    in configs: [VMConfig]
  ) throws -> VMConfig {
    try resolve(identifier, in: configs, id: \.id, name: \.name, emoji: \.emoji)
  }

  /// Returns a case-insensitively unique VM name based on `base` (e.g.
  /// `"Ubuntu 2"` if `"Ubuntu"` is already present in `existing`).
  public static func uniqueName(base: String, existing: [String]) -> String {
    let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
    let root = trimmed.isEmpty ? "Linux" : trimmed
    let used = Set(
      existing.map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      }
    )
    let cappedRoot = String(root.prefix(SecurityValidator.maxVMNameLength))
    if !used.contains(cappedRoot.lowercased()) { return cappedRoot }

    var suffix = 2
    while true {
      let tag = " \(suffix)"
      let prefixLen = max(1, SecurityValidator.maxVMNameLength - tag.count)
      let candidate = String(root.prefix(prefixLen)) + tag
      if !used.contains(candidate.lowercased()) { return candidate }
      suffix += 1
    }
  }

  /// Ensures `name` does not collide (case-insensitively) with another stored
  /// VM, ignoring the VM with `excluding` ID when renaming.
  public func ensureUniqueName(
    _ name: String,
    excluding id: UUID? = nil,
    among configs: [VMConfig]? = nil
  ) throws {
    let lowered = name.lowercased()
    let existing = try configs ?? loadAll()
    if existing.contains(where: {
      $0.id != id && $0.name.lowercased() == lowered
    }) {
      throw VetroError.validation("A machine named '\(name)' already exists.")
    }
  }

  public func ensureDirectories() throws {
    try ensurePrivateDirectory(at: baseDirectory)
    try ensurePrivateDirectory(at: vmsDirectory)
  }

  public func vmDirectory(for id: UUID) -> URL {
    vmsDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
  }

  public func configURL(for id: UUID) -> URL { vmFile(id, "config.json") }
  public func diskURL(for id: UUID) -> URL { vmFile(id, "disk.img") }
  public func nvramURL(for id: UUID) -> URL { vmFile(id, "nvram.bin") }
  public func lockURL(for id: UUID) -> URL { vmFile(id, ".lock") }
  public func savedStateURL(for id: UUID) -> URL {
    vmFile(id, "state.vzvmsave")
  }
  /// Where a save in progress is written; renamed into place when complete.
  internal func savingStateURL(for id: UUID) -> URL {
    vmFile(id, ".state.vzvmsave.tmp")
  }

  /// `true` when the machine was saved to disk and resumes where it left off.
  public func hasSavedState(id: UUID) -> Bool {
    var info = stat()
    return lstat(savedStateURL(for: id).path, &info) == 0
      && (info.st_mode & S_IFMT) == S_IFREG
  }

  /// Forgets a saved machine state so the next start boots from scratch.
  /// Takes the machine's lock, so it never races a resume.
  public func discardSavedState(id: UUID, name: String) throws {
    let lock = try acquireLock(for: id, name: name)
    defer { lock.release() }
    removeSavedState(id: id)
  }

  /// Removes the saved state (and any interrupted save) with the lock held.
  internal func removeSavedState(id: UUID) {
    unlink(savedStateURL(for: id).path)
    unlink(savingStateURL(for: id).path)
  }

  public func vmDirectoryExists(for id: UUID) -> Bool {
    FileManager.default.fileExists(atPath: vmDirectory(for: id).path)
  }

  /// Returns `true` if any process currently holds this VM's `.lock`.
  public func isLocked(id: UUID) -> Bool {
    VMLock.isLocked(for: vmDirectory(for: id))
  }

  internal func acquireLock(
    for id: UUID,
    name: String = "The machine"
  ) throws -> VMLock {
    try VMLock(path: lockURL(for: id).path, name: name)
  }

  /// Creates a new VM directory (0700), sparse disk image, and atomic config.
  @discardableResult
  public func create(_ input: VMConfig) throws -> VMConfig {
    try ensureDirectories()

    var config = input
    config.name = try SecurityValidator.validateVMName(config.name)
    try ensureUniqueName(config.name)
    config.emoji = try SecurityValidator.validateEmoji(config.emoji)
    config.createdAt = truncSec(config.createdAt)
    config.lastStartedAt = config.lastStartedAt.map(truncSec)
    config.machineIdentifierData =
      config.machineIdentifierData
      ?? VZGenericMachineIdentifier().dataRepresentation
    config.macAddress =
      config.macAddress ?? VZMACAddress.randomLocallyAdministered().string
    try SecurityValidator.validateConfig(
      config,
      validateISO: true,
      validateSharedFolders: true
    )

    let dir = vmDirectory(for: config.id)
    let fm = FileManager.default
    guard !fm.fileExists(atPath: dir.path) else {
      throw VetroError.operation("Virtual machine already exists: \(config.id)")
    }

    try ensurePrivateDirectory(at: dir)
    do {
      try DiskImage.createSparse(
        at: diskURL(for: config.id),
        sizeGiB: config.diskSizeGiB
      )
      try save(config, alreadyValidated: true)
    } catch {
      try? fm.removeItem(at: dir)
      throw error
    }
    return config
  }

  /// Creates a new VM from a stopped one. The disk and EFI variables are
  /// APFS clones (`clonefile`), so this is instant and shares unchanged
  /// blocks with the source. The clone gets a fresh machine identifier and
  /// MAC address; settings, sharing and security posture are copied as-is.
  @discardableResult
  public func clone(id sourceID: UUID, name: String? = nil) throws -> VMConfig {
    // Lock first, so the source can neither start nor change while copied.
    let lock: VMLock
    do {
      lock = try acquireLock(for: sourceID)
    } catch VetroError.inUse {
      let source = try load(id: sourceID)
      throw VetroError.operation(
        "Shut down or force stop \(source.name) before duplicating it."
      )
    }
    defer { lock.release() }
    let source = try load(id: sourceID)
    guard !hasSavedState(id: sourceID) else {
      throw VetroError.operation(
        "Shut down or force stop \(source.name) before duplicating it."
      )
    }
    let others = try loadAll()

    var config = source
    config.id = UUID()
    config.name = try SecurityValidator.validateVMName(
      name ?? Self.uniqueName(base: source.name, existing: others.map(\.name))
    )
    try ensureUniqueName(config.name, among: others)
    config.createdAt = truncSec(Date())
    config.lastStartedAt = nil
    config.machineIdentifierData =
      VZGenericMachineIdentifier().dataRepresentation
    config.macAddress = VZMACAddress.randomLocallyAdministered().string
    try SecurityValidator.validateConfig(config)

    let dir = vmDirectory(for: config.id)
    try ensurePrivateDirectory(at: dir)
    do {
      try Self.clonePrivateFile(
        from: diskURL(for: sourceID),
        to: diskURL(for: config.id)
      )
      try Self.clonePrivateFile(
        from: nvramURL(for: sourceID),
        to: nvramURL(for: config.id),
        optional: true
      )
      try save(config, alreadyValidated: true)
    } catch {
      try? FileManager.default.removeItem(at: dir)
      throw error
    }
    return config
  }

  /// Clones a regular file (never a symlink) with `fclonefileat` from an
  /// `O_NOFOLLOW` descriptor, then makes the copy 0600.
  private static func clonePrivateFile(
    from src: URL,
    to dst: URL,
    optional: Bool = false
  ) throws {
    let fd = open(src.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0, optional, errno == ENOENT { return }
    try POSIXIO.check(fd >= 0, "open \(src.lastPathComponent)")
    defer { close(fd) }
    var info = stat()
    try POSIXIO.check(fstat(fd, &info) == 0, "stat \(src.lastPathComponent)")
    guard (info.st_mode & S_IFMT) == S_IFREG else {
      throw VetroError.operation("refusing non-regular file at \(src.path)")
    }
    if fclonefileat(fd, AT_FDCWD, dst.path, 0) != 0 {
      let code = errno
      if code == ENOTSUP || code == EXDEV {
        throw VetroError.operation(
          "Cloning needs the Vetro data directory on an APFS volume."
        )
      }
      try POSIXIO.check(false, "clone \(src.lastPathComponent)", code: code)
    }
    try POSIXIO.check(
      fchmodat(AT_FDCWD, dst.path, S_IRUSR | S_IWUSR, AT_SYMLINK_NOFOLLOW)
        == 0,
      "chmod 0600"
    )
  }

  /// Atomically writes a VM configuration with 0600 permissions.
  public func save(_ config: VMConfig) throws {
    try save(config, alreadyValidated: false)
  }

  private func save(_ config: VMConfig, alreadyValidated: Bool) throws {
    if !alreadyValidated {
      try SecurityValidator.validateConfig(config)
    }
    try ensurePrivateDirectory(at: vmDirectory(for: config.id))
    let data = try wrap("encode config") {
      try Self.makeEncoder(pretty: true).encode(config)
    }
    try atomicWritePrivate(data, to: configURL(for: config.id))
  }

  /// Loads a single VM configuration by UUID without mutating disk state.
  public func load(id: UUID) throws -> VMConfig {
    let target = configURL(for: id)
    var st = stat()
    guard lstat(target.path, &st) == 0 else {
      throw VetroError.operation("Virtual machine not found: \(id)")
    }
    let config = try wrap("load config for \(id)") {
      let data = try POSIXIO.readRegularFile(
        at: target.path,
        maxBytes: Self.maxConfigBytes
      )
      return try Self.makeDecoder().decode(VMConfig.self, from: data)
    }
    guard config.id == id else {
      throw VetroError.operation(
        "VM config ID \(config.id.uuidString) does not match directory "
          + "\(id.uuidString)"
      )
    }
    return config
  }

  /// Loads all stored VM configurations sorted by creation time, returning
  /// diagnostic warnings for any corrupt or unreadable VM directories.
  public func loadAllWithDiagnostics() throws -> (
    configs: [VMConfig], warnings: [String]
  ) {
    try ensureDirectories()
    let entries = try wrap("list VMs directory") {
      try FileManager.default.contentsOfDirectory(
        at: vmsDirectory,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      )
    }
    var configs: [VMConfig] = []
    var warnings: [String] = []
    for entry in entries {
      guard let id = UUID(uuidString: entry.lastPathComponent) else { continue }
      do {
        configs.append(try load(id: id))
      } catch {
        let msg =
          "Skipped unreadable VM \(id.uuidString): "
          + error.localizedDescription
        Self.logger.error("\(msg, privacy: .public)")
        warnings.append(msg)
      }
    }
    configs.sort { $0.createdAt < $1.createdAt }
    return (configs, warnings)
  }

  /// Loads all stored VM configurations sorted by creation time.
  public func loadAll() throws -> [VMConfig] {
    try loadAllWithDiagnostics().configs
  }

  /// Permanently removes a VM directory and all its disk/NVRAM files.
  public func delete(id: UUID) throws {
    let dir = vmDirectory(for: id)
    guard FileManager.default.fileExists(atPath: dir.path) else {
      throw VetroError.operation("Virtual machine not found: \(id)")
    }
    let lock: VMLock
    do {
      lock = try acquireLock(for: id)
    } catch VetroError.inUse {
      throw VetroError.inUse((try? load(id: id))?.name ?? "The machine")
    }
    defer { lock.release() }
    try wrap("delete VM \(id)") { try FileManager.default.removeItem(at: dir) }
  }

  // MARK: - Private helpers

  private func vmFile(_ id: UUID, _ name: String) -> URL {
    vmDirectory(for: id).appending(path: name, directoryHint: .notDirectory)
  }

  private func truncSec(_ d: Date) -> Date {
    Date(
      timeIntervalSinceReferenceDate: floor(d.timeIntervalSinceReferenceDate))
  }

  private func wrap<T>(_ label: String, _ body: () throws -> T) throws -> T {
    do { return try body() } catch let e as VetroError { throw e } catch {
      throw VetroError.operation(
        "failed to \(label): \(error.localizedDescription)")
    }
  }

  private static func resolve<T>(
    _ identifier: String,
    in items: [T],
    id: (T) -> UUID,
    name: (T) -> String,
    emoji: (T) -> String
  ) throws -> T {
    let q = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else {
      throw VetroError.operation("No virtual machine matches '\(identifier)'")
    }
    if let uuid = UUID(uuidString: q),
      let m = items.first(where: { id($0) == uuid })
    {
      return m
    }
    func unique(_ p: (T) -> Bool) throws -> T? {
      let matches = items.filter(p)
      if matches.count > 1 { throw VetroError.ambiguousVMName(q) }
      return matches.first
    }
    let lowered = q.lowercased()
    if let m = try unique({ name($0).lowercased() == lowered })
      ?? unique({ emoji($0) == q })
    {
      return m
    }
    throw VetroError.operation("No virtual machine matches '\(q)'")
  }

  private func ensurePrivateDirectory(at url: URL) throws {
    let path = url.path
    var info = stat()
    if lstat(path, &info) != 0 {
      try POSIXIO.check(errno == ENOENT, "inspect \(path)")
      try wrap("create \(path)") {
        try FileManager.default.createDirectory(
          at: url,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
      }
      try POSIXIO.check(lstat(path, &info) == 0, "stat \(path)")
    }
    guard (info.st_mode & S_IFMT) == S_IFDIR else {
      throw VetroError.operation("refusing non-directory/symlink at \(path)")
    }
    guard info.st_uid == geteuid() else {
      throw VetroError.operation("directory \(path) not owned by current user")
    }
    try POSIXIO.check(chmod(path, S_IRWXU) == 0, "chmod 0700 \(path)")
  }

  private func atomicWritePrivate(_ data: Data, to target: URL) throws {
    let tmp = target.deletingLastPathComponent()
      .appending(path: ".\(target.lastPathComponent).tmp-\(UUID().uuidString)")
      .path
    let fd = open(
      tmp,
      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
      S_IRUSR | S_IWUSR
    )
    try POSIXIO.check(fd >= 0, "create temp file")

    var done = false
    var closed = false
    defer {
      if !closed { close(fd) }
      if !done { unlink(tmp) }
    }

    try POSIXIO.check(fchmod(fd, S_IRUSR | S_IWUSR) == 0, "fchmod 0600")
    let writeErr = POSIXIO.writeAll(fd: fd, data)
    try POSIXIO.check(writeErr == 0, "write file", code: writeErr)
    _ = fsync(fd)
    closed = true
    try POSIXIO.check(close(fd) == 0, "close temp file")
    try POSIXIO.check(rename(tmp, target.path) == 0, "rename temp file")
    done = true
  }
}

// MARK: - Sparse Raw Disk Images

/// Sparse raw disk image creation and inspection.
public enum DiskImage: Sendable {
  public static let bytesPerGiB: Int64 = Int64(VetroCore.bytesPerGiB)

  public static func createSparse(at url: URL, sizeGiB: Int) throws {
    let byteSize = try validatedBytes(sizeGiB)
    let path = url.path
    let fd = open(
      path,
      O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
      S_IRUSR | S_IWUSR
    )
    try POSIXIO.check(fd >= 0, "create disk image")
    var ok = false
    defer {
      close(fd)
      if !ok { unlink(path) }
    }
    try POSIXIO.check(fchmod(fd, S_IRUSR | S_IWUSR) == 0, "chmod disk 0600")
    try POSIXIO.check(ftruncate(fd, byteSize) == 0, "size sparse disk")
    ok = true
  }

  public static func resize(at url: URL, newSizeGiB: Int) throws {
    let targetBytes = try validatedBytes(newSizeGiB)
    let vmLock: VMLock? =
      url.lastPathComponent == "disk.img"
      ? try VMLock(
        path: url.deletingLastPathComponent().appending(
          path: ".lock",
          directoryHint: .notDirectory
        ).path
      ) : nil
    defer { vmLock?.release() }

    let fd = open(url.path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    try POSIXIO.check(fd >= 0, "open disk image")
    defer { close(fd) }

    var info = stat()
    try POSIXIO.check(fstat(fd, &info) == 0, "stat disk image")
    guard (info.st_mode & S_IFMT) == S_IFREG else {
      throw VetroError.operation("disk image path is not a regular file")
    }
    guard targetBytes >= info.st_size else {
      throw VetroError.operation("shrinking a disk image is not supported")
    }
    if targetBytes > info.st_size {
      try POSIXIO.check(ftruncate(fd, targetBytes) == 0, "resize disk image")
    }
  }

  public static func usageBytes(
    at url: URL
  ) -> (logical: Int64, allocated: Int64)? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return (Int64(info.st_size), Int64(info.st_blocks) * 512)
  }

  private static func validatedBytes(_ sizeGiB: Int) throws -> off_t {
    guard
      (SecurityValidator.minDiskSizeGiB...SecurityValidator.maxDiskSizeGiB)
        .contains(sizeGiB)
    else {
      throw VetroError.validation("disk size \(sizeGiB) GiB outside range")
    }
    return off_t(Int64(sizeGiB) * bytesPerGiB)
  }
}
