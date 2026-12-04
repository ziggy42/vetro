import Foundation
import Testing
import VetroCore

@Suite("VMStore & Sparse Disk")
struct VMStoreAndDiskTests {
  private func makeTempStore() -> (URL, VMStore) {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-store-test-\(UUID().uuidString)")
    return (tempDir, VMStore(baseDirectory: tempDir))
  }

  @Test func defaultBaseDirectoryIsLocalDotVetro() {
    let defaultDir = VMStore.defaultBaseDirectory
    #expect(defaultDir.lastPathComponent == ".vetro")
    #expect(!defaultDir.path.contains("Library/Application Support"))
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

  @Test func thumbnailRoundTrip() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let created = try store.create(VMConfig.makeDefault(name: "ThumbVM"))
    let png = Data([0x89, 0x50, 0x4E, 0x47])
    try store.saveThumbnail(png, for: created.id)

    #expect(store.loadThumbnail(for: created.id) == png)
    let attrs = try FileManager.default.attributesOfItem(
      atPath: store.thumbnailURL(for: created.id).path
    )
    #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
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
}
