import Foundation
import Testing

@testable import VetroCore

@Suite("Security Defaults & Validation")
struct SecurityDefaultsAndValidationTests {
  @Test func secureDefaults() {
    let security = VMSecurityConfig.default
    #expect(!security.clipboardSharing)
    #expect(!security.microphoneEnabled)
    #expect(security.audioOutputEnabled)
    #expect(security.networkMode == .nat)
    #expect(security.sharedFolders.isEmpty)
    #expect(!security.hasSharedFolders)
    #expect(NetworkMode.none.isIsolated)
  }

  @Test func homeDotVetroISOsAllowedWhileVMsAndSharedFoldersBlocked() throws {
    let fakeHome = "/Users/example"
    let homeISO = "\(fakeHome)/.vetro/isos/ubuntu-arm64.iso"
    let homeVMDisk = "\(fakeHome)/.vetro/vms/\(UUID().uuidString)/disk.img"
    let homeSSHISO = "\(fakeHome)/.ssh/fake.iso"

    // Installed users' ~/.vetro/isos/ must be allowed for ISOs.
    try SecurityValidator.enforceISOPathDenylist(homeISO, home: fakeHome)
    // Actual NSHomeDirectory()/.vetro/isos/ must also pass denylist.
    let realHomeISO = (NSHomeDirectory() as NSString).appendingPathComponent(
      ".vetro/isos/ubuntu-arm64.iso"
    )
    try SecurityValidator.enforceISOPathDenylist(realHomeISO)

    // ~/.vetro/vms/ and ~/.ssh/ remain blocked for ISOs.
    #expect(throws: VetroError.self) {
      try SecurityValidator.enforceISOPathDenylist(homeVMDisk, home: fakeHome)
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.enforceISOPathDenylist(homeSSHISO, home: fakeHome)
    }

    // ~/.vetro and ~/.vetro/isos remain blocked for VirtioFS shared folders.
    #expect(throws: VetroError.self) {
      try SecurityValidator.enforcePathDenylist(
        "\(fakeHome)/.vetro", home: fakeHome)
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.enforcePathDenylist(
        "\(fakeHome)/.vetro/isos", home: fakeHome)
    }

    // External drives under /Volumes/<drive>/... are allowed for ISOs and
    // shared folders while bare /Volumes itself remains blocked.
    try SecurityValidator.enforceISOPathDenylist(
      "/Volumes/ExternalSSD/ubuntu-arm64.iso",
      home: fakeHome
    )
    try SecurityValidator.enforcePathDenylist(
      "/Volumes/ExternalSSD/Projects",
      home: fakeHome
    )
    #expect(throws: VetroError.self) {
      try SecurityValidator.enforceISOPathDenylist("/Volumes", home: fakeHome)
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.enforcePathDenylist("/Volumes", home: fakeHome)
    }
  }

  @Test func uniqueMountTagSanitizesAndDeduplicates() throws {
    let url = URL(fileURLWithPath: "/tmp/My Project! (2026)", isDirectory: true)
    let first = try SecurityValidator.uniqueMountTag(for: url, existing: [])
    #expect(first == "My-Project---2026")
    let second = try SecurityValidator.uniqueMountTag(
      for: url,
      existing: ["my-project---2026"]
    )
    #expect(second == "My-Project---2026-2")
    let fallback = try SecurityValidator.uniqueMountTag(
      for: URL(fileURLWithPath: "/tmp/___", isDirectory: true),
      existing: []
    )
    #expect(fallback == "shared")
  }

  @Test func sharedFolderDefaultsToReadOnly() {
    let folder = SharedFolderConfig(hostPath: "/tmp", mountTag: "work")
    #expect(folder.readOnly)
  }

  @Test func vmNameValidation() throws {
    #expect(
      try SecurityValidator.validateVMName("  Ubuntu Work  ") == "Ubuntu Work"
    )
    #expect(
      try SecurityValidator.validateVMName("Ubuntu 24.04..26.04")
        == "Ubuntu 24.04..26.04"
    )

    #expect(throws: VetroError.self) {
      try SecurityValidator.validateVMName("")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateVMName("   \n\t  ")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateVMName(String(repeating: "a", count: 65))
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateVMName("foo/bar")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateVMName("foo\\bar")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateVMName("bad\u{0007}name")
    }
  }

  @Test func emojiValidation() throws {
    #expect(try SecurityValidator.validateEmoji("🐧") == "🐧")
    #expect(try SecurityValidator.validateEmoji("  🦊 ") == "🦊")
    #expect(try SecurityValidator.validateEmoji("🛠️") == "🛠️")

    #expect(throws: VetroError.self) {
      try SecurityValidator.validateEmoji("")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateEmoji("🐧🦊")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateEmoji("/")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateEmoji("\u{0000}")
    }
  }

  @Test func resourceLimitValidation() throws {
    let host = HostResources.current()
    try SecurityValidator.validateResourceLimits(
      cpuCount: host.recommendedCPUs,
      memoryGiB: host.recommendedMemoryGiB,
      diskSizeGiB: 40
    )

    #expect(throws: VetroError.self) {
      try SecurityValidator.validateResourceLimits(
        cpuCount: 0,
        memoryGiB: 2,
        diskSizeGiB: 20
      )
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateResourceLimits(
        cpuCount: 2,
        memoryGiB: 0,
        diskSizeGiB: 20
      )
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateResourceLimits(
        cpuCount: 2,
        memoryGiB: 2,
        diskSizeGiB: 1
      )
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateResourceLimits(
        cpuCount: 2,
        memoryGiB: 2,
        diskSizeGiB: 9_999
      )
    }
    // Memory above HostResources.maxMemoryGiB (leaving macOS headroom) fails.
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateResourceLimits(
        cpuCount: host.recommendedCPUs,
        memoryGiB: host.maxMemoryGiB + 1,
        diskSizeGiB: 40
      )
    }
    // Huge memoryGiB must fail cleanly instead of trapping on UInt64 overflow.
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateResourceLimits(
        cpuCount: 2,
        memoryGiB: Int.max,
        diskSizeGiB: 40
      )
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateResourceLimits(
        cpuCount: 2,
        memoryGiB: 1 << 34,
        diskSizeGiB: 40
      )
    }
  }

  @Test func mountTagValidation() throws {
    #expect(try SecurityValidator.validateMountTag("shared") == "shared")
    #expect(
      try SecurityValidator.validateMountTag("Dev_Box-1") == "Dev_Box-1"
    )

    #expect(throws: VetroError.self) {
      try SecurityValidator.validateMountTag("")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateMountTag("-leading")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateMountTag("has space")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateMountTag("a/b")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateMountTag(String(repeating: "x", count: 33))
    }
  }

  @Test func sharedFolderPathValidation() throws {
    let tmpBase = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-sec-test-\(UUID().uuidString)")
    let allowedDir = tmpBase.appendingPathComponent("projects")
    let regularFile = tmpBase.appendingPathComponent("note.txt")
    let symlinkDir = tmpBase.appendingPathComponent("link-projects")
    let dotVetroDir = tmpBase.appendingPathComponent(".vetro/vms")
    let upperVetroDir = tmpBase.appendingPathComponent("upper/.VETRO/vms")

    try FileManager.default.createDirectory(
      at: allowedDir,
      withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
      at: dotVetroDir,
      withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
      at: upperVetroDir,
      withIntermediateDirectories: true
    )
    try Data("hi".utf8).write(to: regularFile)
    try FileManager.default.createSymbolicLink(
      at: symlinkDir,
      withDestinationURL: allowedDir
    )
    defer { try? FileManager.default.removeItem(at: tmpBase) }

    // Legitimate directory succeeds.
    let validated = try SecurityValidator.validateSharedFolderPath(
      allowedDir.path
    )
    #expect(validated.hasDirectoryPath)

    // Relative, traversal, null-byte, non-directory, and symlink (with or
    // without trailing slash) all fail.
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateSharedFolderPath("relative/path")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateSharedFolderPath(
        allowedDir.path + "/../projects"
      )
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateSharedFolderPath(allowedDir.path + "\0bad")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateSharedFolderPath(regularFile.path)
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateSharedFolderPath(symlinkDir.path)
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateSharedFolderPath(symlinkDir.path + "/")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateSharedFolderPath(symlinkDir.path + "///")
    }

    // Sensitive host paths, their ancestors, and .vetro (case-insensitive)
    // are blocked.
    let userLibrary = (NSHomeDirectory() as NSString)
      .appendingPathComponent("Library")
    let userPrefs = (userLibrary as NSString)
      .appendingPathComponent("Preferences")
    for blocked in [
      "/",
      "/System",
      "/Library",
      "/etc",
      "/usr",
      "/Users",
      "/private",
      "/private/var",
      "/private/var/log",
      NSHomeDirectory(),
      userLibrary,
      userPrefs,
      dotVetroDir.path,
      upperVetroDir.path,
    ] {
      #expect(throws: VetroError.self) {
        try SecurityValidator.validateSharedFolderPath(blocked)
      }
    }
  }

  @Test func isoPathValidation() throws {
    let tmpBase = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-iso-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: tmpBase,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: tmpBase) }

    let isoFile = tmpBase.appendingPathComponent("ubuntu.iso")
    let txtFile = tmpBase.appendingPathComponent("notes.txt")
    try Data(repeating: 0, count: 64).write(to: isoFile)
    try Data("nope".utf8).write(to: txtFile)

    let validated = try SecurityValidator.validateISOPath(isoFile.path)
    #expect(validated.lastPathComponent == "ubuntu.iso")

    #expect(throws: VetroError.self) {
      try SecurityValidator.validateISOPath(txtFile.path)
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateISOPath(tmpBase.path)
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateISOPath(tmpBase.path + "/missing.iso")
    }
    #expect(throws: VetroError.self) {
      try SecurityValidator.validateISOPath(tmpBase.path + "/../ubuntu.iso")
    }

    // Cross-VM disk images under .vetro/vms/ must be blocked while .vetro/isos/
    // stays allowed.
    let vmDiskDir = tmpBase.appendingPathComponent(
      ".vetro/vms/\(UUID().uuidString)"
    )
    let isosDir = tmpBase.appendingPathComponent(".vetro/isos")
    try FileManager.default.createDirectory(
      at: vmDiskDir,
      withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
      at: isosDir,
      withIntermediateDirectories: true
    )
    let otherDisk = vmDiskDir.appendingPathComponent("disk.img")
    let allowedISO = isosDir.appendingPathComponent("ubuntu.iso")
    try Data(repeating: 0, count: 64).write(to: otherDisk)
    try Data(repeating: 0, count: 64).write(to: allowedISO)

    #expect(throws: VetroError.self) {
      try SecurityValidator.validateISOPath(otherDisk.path)
    }
    _ = try SecurityValidator.validateISOPath(allowedISO.path)
  }

  @Test func duplicateMountTagsRejected() throws {
    let tmpBase = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-dup-test-\(UUID().uuidString)")
    let dirA = tmpBase.appendingPathComponent("a")
    let dirB = tmpBase.appendingPathComponent("b")
    try FileManager.default.createDirectory(
      at: dirA,
      withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
      at: dirB,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: tmpBase) }

    var config = VMConfig.makeDefault(name: "DupTest")
    config.security.sharedFolders = [
      SharedFolderConfig(hostPath: dirA.path, mountTag: "Work"),
      SharedFolderConfig(hostPath: dirB.path, mountTag: "work"),
    ]

    #expect(throws: VetroError.self) {
      try SecurityValidator.validateConfig(config)
    }
  }
}
