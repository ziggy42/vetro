import Foundation
import Testing

@testable import VetroCore

@Suite("VMStore & Sparse Disk")
struct VMStoreAndDiskTests {
  private func makeTempStore() -> (URL, VMStore) {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-store-test-\(UUID().uuidString)")
    return (tempDir, VMStore(baseDirectory: tempDir))
  }

  @Test func defaultBaseDirectoryResolutionOrder() {
    let defaultDir = VMStore.defaultBaseDirectory
    #expect(defaultDir.lastPathComponent == ".vetro")
    #expect(!defaultDir.path.contains("Library/Application Support"))

    let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
    let repoRoot = URL(fileURLWithPath: "/tmp/vetro-repo", isDirectory: true)
    let isRepo: (URL) -> Bool = {
      $0.standardizedFileURL.path == repoRoot.standardizedFileURL.path
        || $0.standardizedFileURL.path == "/private/tmp/vetro-repo"
    }

    // 1. VETRO_DATA_DIR always wins.
    let envResolved = VMStore.resolveBaseDirectory(
      environment: ["VETRO_DATA_DIR": "/tmp/custom-vetro"],
      executableURL: URL(
        fileURLWithPath: "/Applications/Vetro.app/Contents/MacOS/Vetro"
      ),
      homeDirectory: home,
      isProjectRoot: isRepo
    )
    #expect(envResolved.path == "/tmp/custom-vetro")

    // 2. Dev checkouts under <repo>/build/... or <repo>/.build/... use
    //    <repo>/.vetro (both GUI bundle and CLI binaries).
    let devBinaries = [
      repoRoot.appendingPathComponent("build/Vetro.app/Contents/MacOS/Vetro"),
      repoRoot.appendingPathComponent("build/Vetro.app/Contents/Helpers/vetro"),
      repoRoot.appendingPathComponent("build/vetro"),
      repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/vetro"),
    ]
    for bin in devBinaries {
      let resolved = VMStore.resolveBaseDirectory(
        environment: [:],
        executableURL: bin,
        homeDirectory: home,
        isProjectRoot: isRepo
      )
      #expect(resolved.lastPathComponent == ".vetro")
      #expect(
        resolved.deletingLastPathComponent().lastPathComponent == "vetro-repo")
    }

    // 3. Installed GUI, installed CLI, DMG/translocated launches, and non-repo
    //    directories all share ~/.vetro (never /Applications/.vetro or cwd).
    let installedBinaries = [
      URL(fileURLWithPath: "/Applications/Vetro.app/Contents/MacOS/Vetro"),
      URL(fileURLWithPath: "/Applications/Vetro.app/Contents/Helpers/vetro"),
      URL(fileURLWithPath: "/usr/local/bin/vetro"),
      URL(
        fileURLWithPath: "/Volumes/Vetro 0.0.2/Vetro.app/Contents/MacOS/Vetro"),
      URL(fileURLWithPath: "/tmp/not-a-repo/build/vetro"),
    ]
    for bin in installedBinaries {
      let resolved = VMStore.resolveBaseDirectory(
        environment: [:],
        executableURL: bin,
        homeDirectory: home,
        isProjectRoot: isRepo
      )
      #expect(resolved.path == "/Users/example/.vetro")
      #expect(!resolved.path.hasPrefix("/Applications"))
    }
  }

  @Test func storeCreatesPrivateDirectories0700AndFiles0600() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var config = VMConfig.makeDefault(name: "Ubuntu Lab", emoji: "🔬")
    config.diskSizeGiB = 10
    let saved = try store.create(config)

    let fm = FileManager.default
    let dirPaths = [
      store.baseDirectory.path,
      store.vmsDirectory.path,
      store.vmDirectory(for: saved.id).path,
    ]
    for path in dirPaths {
      let attrs = try fm.attributesOfItem(atPath: path)
      let mode = attrs[.posixPermissions] as? NSNumber
      #expect(mode?.intValue == 0o700)
    }
    // Vetro must not auto-create a managed ISOs directory.
    let legacyISOs = store.baseDirectory.appendingPathComponent("isos").path
    #expect(!fm.fileExists(atPath: legacyISOs))

    for path in [
      store.configURL(for: saved.id).path,
      store.diskURL(for: saved.id).path,
    ] {
      let attrs = try fm.attributesOfItem(atPath: path)
      let mode = attrs[.posixPermissions] as? NSNumber
      #expect(mode?.intValue == 0o600)
    }
  }

  @Test func storeCRUDAndPersistence() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let input = VMConfig.makeDefault(name: "  Dev Box ", emoji: "🛠️")
    let created = try store.create(input)

    #expect(created.name == "Dev Box")
    #expect(created.machineIdentifierData != nil)
    #expect(created.macAddress != nil)

    let loaded = try store.load(id: created.id)
    #expect(loaded == created)

    let all = try store.loadAll()
    #expect(all.count == 1)
    #expect(all.first?.id == created.id)

    var modified = loaded
    modified.name = "Dev Box Updated"
    modified.security.networkMode = .none
    try store.save(modified)

    let reloaded = try store.load(id: created.id)
    #expect(reloaded.name == "Dev Box Updated")
    #expect(reloaded.security.networkMode == .none)

    try store.delete(id: created.id)
    #expect(throws: VetroError.self) {
      try store.load(id: created.id)
    }
    #expect(try store.loadAll().isEmpty)
  }

  @Test func sparseDiskCreationResizeAndProtection() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try store.ensureDirectories()
    let diskURL = tempDir.appendingPathComponent("test.img")

    try DiskImage.createSparse(at: diskURL, sizeGiB: 10)
    let usage = try #require(DiskImage.usageBytes(at: diskURL))
    #expect(usage.logical == 10 * DiskImage.bytesPerGiB)
    #expect(usage.allocated < 10 * 1_048_576)

    // Refuses overwrite of existing disk.
    #expect(throws: VetroError.self) {
      try DiskImage.createSparse(at: diskURL, sizeGiB: 10)
    }

    // Growing succeeds.
    try DiskImage.resize(at: diskURL, newSizeGiB: 12)
    #expect(
      DiskImage.usageBytes(at: diskURL)?.logical == 12 * DiskImage.bytesPerGiB
    )

    // Shrinking is rejected.
    #expect(throws: VetroError.self) {
      try DiskImage.resize(at: diskURL, newSizeGiB: 8)
    }
  }

  @Test func decodesLegacyJSONWithUnknownDisplayScaleKey() throws {
    let defaultConfig = VMConfig.makeDefault(name: "Scale Test")
    #expect(defaultConfig.displayWidth == 1_680)
    #expect(defaultConfig.displayHeight == 1_050)

    // Legacy config.json containing removed `displayScale` key decodes cleanly
    // via synthesized Codable.
    let legacyJSON = """
      {
        "cpuCount": 4,
        "createdAt": "2026-12-03T20:00:00Z",
        "diskSizeGiB": 40,
        "displayHeight": 800,
        "displayScale": "retina",
        "displayWidth": 1280,
        "emoji": "🐧",
        "id": "11111111-2222-3333-4444-555555555555",
        "memoryGiB": 4,
        "name": "Legacy VM",
        "security": {
          "audioOutputEnabled": true,
          "clipboardSharing": false,
          "microphoneEnabled": false,
          "networkMode": "nat",
          "sharedFolders": []
        }
      }
      """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode(
      VMConfig.self,
      from: Data(legacyJSON.utf8)
    )
    #expect(decoded.name == "Legacy VM")
    #expect(decoded.displayWidth == 1_280)
  }

  @Test func deletedISOAutoEjectsOnLoadAndNeverBricksConfig() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try store.ensureDirectories()
    let isoURL = tempDir.appendingPathComponent("ubuntu-arm64.iso")
    try Data(repeating: 0, count: 128).write(to: isoURL)

    let created = try store.create(
      VMConfig.makeDefault(name: "Installed Linux", isoPath: isoURL.path)
    )
    #expect(created.isoPath == isoURL.path)

    // Delete the ISO after installation.
    try FileManager.default.removeItem(at: isoURL)

    // Existing config remains valid for settings edits (e.g. clipboard toggle).
    var edited = created
    edited.security.clipboardSharing = true
    try SecurityValidator.validateConfig(edited)

    // Loading from store cleanly auto-ejects the missing ISO and persists it.
    let reloaded = try store.load(id: created.id)
    #expect(reloaded.isoPath == nil)
    let secondLoad = try store.load(id: created.id)
    #expect(secondLoad.isoPath == nil)
  }

  @Test
  @MainActor
  func vmFlockPreventsConcurrentLockDeleteAndResize() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var config = VMConfig.makeDefault(name: "Locked Box")
    config.diskSizeGiB = 10
    let created = try store.create(config)

    let manager = VMManager(store: store)
    let runtime = try #require(manager.vm(for: created.id))
    #expect(!store.isLocked(id: created.id))
    #expect(!runtime.isLockedExternally)
    #expect(!runtime.isBusy)

    let lock = try store.acquireLock(for: created.id)
    defer { lock.release() }

    // Lock file must have strict 0600 permissions and probe as locked.
    let attrs = try FileManager.default.attributesOfItem(
      atPath: store.lockURL(for: created.id).path
    )
    #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    #expect(store.isLocked(id: created.id))
    manager.refreshExternalStates()
    #expect(runtime.isLockedExternally)
    #expect(runtime.isBusy)
    #expect(runtime.makeInfo().runningExternally)

    // Hardware edits, second acquire, delete, and disk resize all fail while
    // locked externally.
    var modified = runtime.config
    modified.cpuCount = max(1, modified.cpuCount == 1 ? 2 : 1)
    #expect(throws: VetroError.self) {
      try runtime.updateConfig(modified)
    }
    #expect(throws: VetroError.self) {
      _ = try store.acquireLock(for: created.id)
    }
    #expect(throws: VetroError.self) {
      try store.delete(id: created.id)
    }
    #expect(throws: VetroError.self) {
      try DiskImage.resize(
        at: store.diskURL(for: created.id),
        newSizeGiB: 12
      )
    }

    // Releasing the lock clears external state and allows resize and delete.
    lock.release()
    #expect(!store.isLocked(id: created.id))
    manager.refreshExternalStates()
    #expect(!runtime.isLockedExternally)
    #expect(!runtime.isBusy)
    try DiskImage.resize(at: store.diskURL(for: created.id), newSizeGiB: 12)
    try store.delete(id: created.id)
  }

  @Test
  @MainActor
  func uniqueVMNamesEnforcedOnCreateAndRename() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    #expect(VMStore.uniqueName(base: "Ubuntu", existing: []) == "Ubuntu")
    #expect(
      VMStore.uniqueName(base: "Ubuntu", existing: ["ubuntu", "Ubuntu 2"])
        == "Ubuntu 3"
    )

    let manager = VMManager(store: store)
    let first = try manager.createVM(VMConfig.makeDefault(name: "Ubuntu"))
    let second = try manager.createVM(VMConfig.makeDefault(name: "Debian"))

    // Duplicate name on create (case-insensitive, trimmed) is rejected.
    #expect(throws: VetroError.self) {
      _ = try manager.createVM(VMConfig.makeDefault(name: "  ubuntu  "))
    }

    // Renaming second VM to collide with first VM is rejected.
    var collide = second.config
    collide.name = "UBUNTU"
    #expect(throws: VetroError.self) {
      try manager.updateVM(collide)
    }

    // Case-only self-rename succeeds.
    var selfRename = first.config
    selfRename.name = "ubuntu"
    try manager.updateVM(selfRename)
    #expect(first.config.name == "ubuntu")
  }

  @Test func vmInfoFlagsMissingISO() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try store.ensureDirectories()

    let isoURL = tempDir.appendingPathComponent("linux-arm64.iso")
    try Data(repeating: 0, count: 64).write(to: isoURL)

    let cfg = try store.create(
      VMConfig.makeDefault(name: "ISO Check", isoPath: isoURL.path)
    )
    #expect(!VMInfo(config: cfg, state: .stopped).isoMissing)

    try FileManager.default.removeItem(at: isoURL)
    #expect(VMInfo(config: cfg, state: .stopped).isoMissing)
  }
}
