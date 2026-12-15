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

    // 1. VETRO_DATA_DIR always wins.
    let envResolved = VMStore.resolveBaseDirectory(
      environment: ["VETRO_DATA_DIR": "/tmp/custom-vetro"],
      homeDirectory: home
    )
    #expect(envResolved.path == "/tmp/custom-vetro")

    // 2. Otherwise always defaults to ~/.vetro.
    let defaultResolved = VMStore.resolveBaseDirectory(
      environment: [:],
      homeDirectory: home
    )
    #expect(defaultResolved.path == "/Users/example/.vetro")

    let emptyEnvResolved = VMStore.resolveBaseDirectory(
      environment: ["VETRO_DATA_DIR": ""],
      homeDirectory: home
    )
    #expect(emptyEnvResolved.path == "/Users/example/.vetro")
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

  @Test func cloneCopiesDiskWithFreshIdentity() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Base", emoji: "🧪")
    input.diskSizeGiB = 10
    input.security.networkMode = .none
    let source = try store.create(input)
    let marker = Data("installed".utf8)
    let handle = try FileHandle(forWritingTo: store.diskURL(for: source.id))
    try handle.write(contentsOf: marker)
    try handle.close()
    try Data("efi".utf8).write(to: store.nvramURL(for: source.id))

    let clone = try store.clone(id: source.id)
    #expect(clone.name == "Base 2")
    #expect(clone.id != source.id)
    #expect(clone.emoji == source.emoji)
    #expect(clone.security == source.security)
    #expect(clone.machineIdentifierData != source.machineIdentifierData)
    #expect(clone.macAddress != source.macAddress)
    #expect(try store.load(id: clone.id) == clone)

    let fm = FileManager.default
    let cloneDisk = store.diskURL(for: clone.id)
    let head = try FileHandle(forReadingFrom: cloneDisk)
    #expect(try head.read(upToCount: marker.count) == marker)
    try head.close()
    #expect(
      DiskImage.usageBytes(at: cloneDisk)?.logical
        == 10 * DiskImage.bytesPerGiB
    )
    #expect(
      try Data(contentsOf: store.nvramURL(for: clone.id)) == Data("efi".utf8)
    )
    for url in [cloneDisk, store.nvramURL(for: clone.id)] {
      let mode = try fm.attributesOfItem(atPath: url.path)[.posixPermissions]
      #expect((mode as? NSNumber)?.intValue == 0o600)
    }

    // Writes to the clone never reach the source.
    let writer = try FileHandle(forWritingTo: cloneDisk)
    try writer.write(contentsOf: Data("changed!!".utf8))
    try writer.close()
    let src = try FileHandle(forReadingFrom: store.diskURL(for: source.id))
    #expect(try src.read(upToCount: marker.count) == marker)
    try src.close()

    let named = try store.clone(id: source.id, name: "Task 42")
    #expect(named.name == "Task 42")
    #expect(throws: VetroError.self) {
      try store.clone(id: source.id, name: "task 42")
    }
  }

  @Test func cloneRefusesSymlinkedDisk() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Linked")
    input.diskSizeGiB = 10
    let source = try store.create(input)
    let target = tempDir.appendingPathComponent("elsewhere.img")
    try Data("secret".utf8).write(to: target)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o644],
      ofItemAtPath: target.path
    )
    let disk = store.diskURL(for: source.id)
    try FileManager.default.removeItem(at: disk)
    try FileManager.default.createSymbolicLink(
      at: disk,
      withDestinationURL: target
    )

    #expect(throws: VetroError.self) { try store.clone(id: source.id) }
    let mode = try FileManager.default.attributesOfItem(atPath: target.path)[
      .posixPermissions]
    #expect((mode as? NSNumber)?.intValue == 0o644)
    #expect(try store.loadAll().count == 1)
  }

  @Test func cloneReportsLockErrorsThatAreNotContention() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Odd Lock")
    input.diskSizeGiB = 10
    let source = try store.create(input)
    let lockURL = store.lockURL(for: source.id)
    try? FileManager.default.removeItem(at: lockURL)
    try FileManager.default.createSymbolicLink(
      at: lockURL,
      withDestinationURL: tempDir.appendingPathComponent("elsewhere")
    )

    do {
      _ = try store.clone(id: source.id)
      Issue.record("clone should fail")
    } catch let error as VetroError {
      guard case .operation(let message) = error,
        message.hasPrefix("Shut down")
      else { return }
      Issue.record("a broken lock file must not read as a running machine")
    }
  }

  @Test func cloneRefusesRunningSource() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Busy")
    input.diskSizeGiB = 10
    let source = try store.create(input)
    let lock = try store.acquireLock(for: source.id)
    defer { lock.release() }

    #expect(
      throws: VetroError.operation(
        "Shut down or force stop Busy before duplicating it."
      )
    ) { try store.clone(id: source.id) }
    #expect(try store.loadAll().count == 1)
  }

  @Test func savedStateReadsAsPausedForPeople() {
    #expect(VMState.saved.displayName == "Paused")
    #expect(VMState.paused.displayName == "Paused")
    #expect(VMState.resuming.displayName == "Resuming…")
    #expect(VMState.saved.isPaused && VMState.paused.isPaused)
    #expect(!VMState.saved.isActive)
    #expect(!VMState.saved.isTransitioning)
  }

  @Test func deleteNamesTheMachineInUse() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Busy")
    input.diskSizeGiB = 10
    let config = try store.create(input)
    let lock = try store.acquireLock(for: config.id)
    defer { lock.release() }

    #expect(throws: VetroError.inUse("Busy")) {
      try store.delete(id: config.id)
    }
    #expect(try store.loadAll().count == 1)
  }

  @Test @MainActor func savedMachineLoadsPausedAndGuardsItsDisk() async throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Saved")
    input.diskSizeGiB = 10
    let config = try store.create(input)
    #expect(!store.hasSavedState(id: config.id))
    try Data("memory".utf8).write(to: store.savedStateURL(for: config.id))
    #expect(store.hasSavedState(id: config.id))

    let runtime = VMRuntime(config: config, store: store)
    #expect(runtime.state == .saved)
    #expect(runtime.state.isBusy)
    #expect(VMInfo(offline: config, store: store).state == .saved)

    // Its disk must stay as saved: no clone, no hardware changes.
    #expect(throws: VetroError.self) { try store.clone(id: config.id) }
    var bigger = config
    bigger.diskSizeGiB = 12
    #expect(throws: VetroError.self) { try runtime.updateConfig(bigger) }
    var renamed = config
    renamed.name = "Renamed"
    try runtime.updateConfig(renamed)

    // Force stop forgets where it left off.
    try await runtime.forceStop()
    #expect(runtime.state == .stopped)
    #expect(!store.hasSavedState(id: config.id))
    #expect(!runtime.state.isBusy)
  }

  @Test @MainActor func failedResumeKeepsTheSavedMachinePaused() async throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try store.ensureDirectories()
    let iso = tempDir.appendingPathComponent("installer.iso")
    try Data(count: 4096).write(to: iso)
    var input = VMConfig.makeDefault(name: "Gone")
    input.diskSizeGiB = 10
    input.isoPath = iso.path
    let config = try store.create(input)
    try Data("memory".utf8).write(to: store.savedStateURL(for: config.id))
    let runtime = VMRuntime(config: config, store: store)

    // Ejecting would change the devices the memory was saved with, so both
    // routes point at the way out instead of at each other.
    let paused = VetroError.operation("Shut down or force stop Gone first")
    await #expect(throws: paused) { try await runtime.ejectISO() }
    var ejected = config
    ejected.isoPath = nil
    #expect(throws: paused) { try runtime.updateConfig(ejected) }
    #expect(runtime.config.isoPath == iso.path)

    // A failure before the memory is used keeps it, so it can still be
    // resumed once the image is back, or force-stopped.
    try FileManager.default.removeItem(at: iso)
    await #expect(throws: VetroError.self) { try await runtime.start() }
    #expect(runtime.state == .saved)
    #expect(
      runtime.lastError?.hasSuffix(
        "Put it back to resume Gone, or force stop it to start over."
      ) == true
    )
    #expect(store.hasSavedState(id: config.id))
    #expect(!store.isLocked(id: config.id))

    // Discarding takes the lock, so it cannot race a resume.
    let lock = try store.acquireLock(for: config.id)
    #expect(throws: VetroError.inUse("Gone")) {
      try store.discardSavedState(id: config.id, name: "Gone")
    }
    lock.release()
    try store.discardSavedState(id: config.id, name: "Gone")
    #expect(!store.hasSavedState(id: config.id))
  }

  @Test @MainActor func reloadPicksUpSavedStateChanges() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Reload")
    input.diskSizeGiB = 10
    let config = try store.create(input)
    let manager = VMManager(store: store)
    let runtime = try #require(manager.vm(for: config.id))
    #expect(runtime.state == .stopped)

    try Data("memory".utf8).write(to: store.savedStateURL(for: config.id))
    manager.reload()
    #expect(runtime.state == .saved)
    try store.discardSavedState(id: config.id, name: config.name)
    manager.reload()
    #expect(runtime.state == .stopped)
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

  @Test func loadPreservesMissingISOAndNeverMutatesDisk() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try store.ensureDirectories()
    let isoURL = tempDir.appendingPathComponent("ubuntu-arm64.iso")
    try Data(repeating: 0, count: 128).write(to: isoURL)

    let created = try store.create(
      VMConfig.makeDefault(name: "Installed Linux", isoPath: isoURL.path)
    )
    #expect(created.isoPath == isoURL.path)

    let beforeBytes = try Data(contentsOf: store.configURL(for: created.id))
    // Remove the ISO (e.g. external drive unmounted).
    try FileManager.default.removeItem(at: isoURL)

    // Existing config remains valid for non-ISO settings edits.
    var edited = created
    edited.security.clipboardSharing = true
    try SecurityValidator.validateConfig(edited)

    // Loading from store is strictly read-only and preserves `isoPath`.
    let reloaded = try store.load(id: created.id)
    #expect(reloaded.isoPath == isoURL.path)
    let afterBytes = try Data(contentsOf: store.configURL(for: created.id))
    #expect(afterBytes == beforeBytes)
    #expect(VMInfo(config: reloaded, state: .stopped).isoMissing)
  }

  @Test
  @MainActor
  func loadAllWithDiagnosticsSurfacesCorruptConfigs() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let healthy = try store.create(VMConfig.makeDefault(name: "Healthy VM"))
    let corruptID = UUID()
    let corruptDir = store.vmDirectory(for: corruptID)
    try FileManager.default.createDirectory(
      at: corruptDir,
      withIntermediateDirectories: true
    )
    try Data("{not valid json".utf8).write(to: store.configURL(for: corruptID))

    let (configs, warnings) = try store.loadAllWithDiagnostics()
    #expect(configs.map(\.id) == [healthy.id])
    #expect(warnings.count == 1)
    #expect(warnings[0].contains(corruptID.uuidString))

    let manager = VMManager(store: store)
    #expect(manager.vms.map(\.id) == [healthy.id])
    #expect(manager.lastError?.contains(corruptID.uuidString) == true)
  }

  @Test
  @MainActor
  func vmLockEnforcesExclusivityAcrossProcesses() async throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var config = VMConfig.makeDefault(name: "Locked Box")
    config.diskSizeGiB = 10
    let created = try store.create(config)

    let manager = VMManager(store: store)
    let runtime = try #require(manager.vm(for: created.id))
    #expect(!store.isLocked(id: created.id))
    #expect(!runtime.state.isBusy)

    let lock = try store.acquireLock(for: created.id)
    defer { lock.release() }

    // Lock file must have strict 0600 permissions and probe as locked without
    // dropping the in-process fcntl lock.
    let attrs = try FileManager.default.attributesOfItem(
      atPath: store.lockURL(for: created.id).path
    )
    #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    #expect(store.isLocked(id: created.id))
    // Starting, hardware edits, second acquire, delete, and disk resize all
    // fail while locked.
    await #expect(
      throws: VetroError.inUse("Locked Box")
    ) { try await runtime.start() }
    #expect(runtime.state == .stopped)
    var modified = runtime.config
    modified.cpuCount = max(1, modified.cpuCount == 1 ? 2 : 1)
    #expect(throws: VetroError.inUse("Locked Box")) {
      try runtime.updateConfig(modified)
    }
    var grown = runtime.config
    grown.diskSizeGiB = 12
    #expect(throws: VetroError.inUse("Locked Box")) {
      try runtime.updateConfig(grown)
    }
    let diskAttrs = try FileManager.default.attributesOfItem(
      atPath: store.diskURL(for: created.id).path
    )
    #expect((diskAttrs[.size] as? NSNumber)?.int64Value == 10 << 30)
    #expect(throws: VetroError.self) {
      _ = try store.acquireLock(for: created.id)
    }
    #expect(throws: VetroError.self) {
      try store.delete(id: created.id)
    }

    // Releasing the lock clears state and allows cross-process verification,
    // resize, and delete.
    lock.release()
    #expect(!store.isLocked(id: created.id))
    #expect(!runtime.state.isBusy)

    // Cross-process fcntl(F_SETLK) lock must report the child's exact PID.
    let lockPath = store.lockURL(for: created.id).path
    let readyPipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    proc.arguments = [
      "-c",
      """
      import fcntl, os, struct, sys, time
      fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
      fcntl.fcntl(fd, 8, struct.pack("qqihh", 0, 0, 0, 3, os.SEEK_SET))
      os.write(1, b"R")
      time.sleep(10)
      """,
      lockPath,
    ]
    proc.standardOutput = readyPipe
    try proc.run()
    defer {
      if proc.isRunning { proc.terminate() }
      proc.waitUntilExit()
    }
    let readyByte = readyPipe.fileHandleForReading.readData(ofLength: 1)
    #expect(readyByte == Data("R".utf8))
    #expect(store.isLocked(id: created.id))
    #expect(throws: VetroError.self) {
      _ = try store.acquireLock(for: created.id)
    }
    proc.terminate()
    proc.waitUntilExit()

    #expect(!store.isLocked(id: created.id))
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

  @Test func loadRejectsConfigWithMismatchedDirectoryUUID() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let orig = try store.create(VMConfig.makeDefault(name: "Original"))
    let copiedID = UUID()
    let copiedDir = store.vmDirectory(for: copiedID)
    try FileManager.default.createDirectory(
      at: copiedDir,
      withIntermediateDirectories: true
    )
    let raw = try Data(contentsOf: store.configURL(for: orig.id))
    try raw.write(to: store.configURL(for: copiedID))

    #expect(throws: VetroError.self) {
      _ = try store.load(id: copiedID)
    }

    let (configs, warnings) = try store.loadAllWithDiagnostics()
    #expect(configs.map(\.id) == [orig.id])
    #expect(warnings.count == 1)
    #expect(warnings[0].contains(copiedID.uuidString))
  }

  @Test
  @MainActor
  func reloadPreservesActiveVMAndDeduplicatesCorruptWarnings() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let cfg = try store.create(VMConfig.makeDefault(name: "Active VM"))
    let manager = VMManager(store: store)
    let runtime = try #require(manager.vm(for: cfg.id))
    runtime.setStateForTesting(.running)

    // Corrupt the running VM's config.json on disk.
    try Data("{corrupt".utf8).write(to: store.configURL(for: cfg.id))

    manager.reload()
    // Active VM stays tracked and warning is reported once.
    #expect(manager.vms.map(\.id) == [cfg.id])
    #expect(manager.lastError?.contains(cfg.id.uuidString) == true)

    // Subsequent reload with the same corrupt file does not re-alert.
    manager.lastError = nil
    manager.reload()
    #expect(manager.vms.map(\.id) == [cfg.id])
    #expect(manager.lastError == nil)
  }

  @Test
  @MainActor
  func deletedSharedFolderDoesNotBlockSaveEjectOrUnrelatedEdits() async throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let shareDir = tempDir.appendingPathComponent("shared-work")
    let isoURL = tempDir.appendingPathComponent("install.iso")
    try FileManager.default.createDirectory(
      at: shareDir,
      withIntermediateDirectories: true
    )
    try Data(repeating: 0, count: 64).write(to: isoURL)

    var cfg = VMConfig.makeDefault(name: "Folder VM", isoPath: isoURL.path)
    cfg.security.sharedFolders = [
      SharedFolderConfig(hostPath: shareDir.path, mountTag: "work")
    ]
    let created = try store.create(cfg)
    let runtime = VMRuntime(config: created, store: store)

    // Remove the shared folder from disk.
    try FileManager.default.removeItem(at: shareDir)

    // Ejecting ISO, saving, and unrelated config edits must still succeed.
    try await runtime.ejectISO()
    #expect(runtime.config.isoPath == nil)

    var renamed = runtime.config
    renamed.name = "Renamed Folder VM"
    renamed.security.clipboardSharing = true
    try runtime.updateConfig(renamed)
    #expect(runtime.config.name == "Renamed Folder VM")

    // Adding a NEW non-existent folder still fails validation.
    var badAdd = runtime.config
    badAdd.security.sharedFolders.append(
      SharedFolderConfig(
        hostPath: tempDir.appendingPathComponent("never-existed").path,
        mountTag: "missing"
      )
    )
    #expect(throws: VetroError.self) {
      try runtime.updateConfig(badAdd)
    }

    // Boot-time config builder fails loudly with an actionable error.
    do {
      _ = try VZConfigBuilder.buildUnvalidated(
        for: runtime.config,
        store: store
      )
      Issue.record("Expected missing shared folder to throw validation error")
    } catch VetroError.validation(let message) {
      #expect(message.contains("Shared folder not found"))
    }
  }
}
