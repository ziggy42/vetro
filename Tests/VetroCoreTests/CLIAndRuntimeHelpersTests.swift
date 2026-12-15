import Darwin
import Foundation
import Testing

@testable import VetroCLI
@testable import VetroCore

@Suite("CLI & Runtime Helpers")
struct CLIAndRuntimeHelpersTests {
  private func makeShortTempDir() throws -> URL {
    let tag = String(UUID().uuidString.prefix(8))
    let dir = URL(fileURLWithPath: "/tmp/vh-\(tag)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true
    )
    return dir
  }

  // MARK: - VMInfo

  @Test func vmInfoStateIsTypedButEncodesAsPlainString() throws {
    let config = VMConfig.makeDefault(name: "Ubuntu")
    let info = VMInfo(config: config, state: .paused)
    let data = try IPCConstants.encoder.encode(info)
    let object = try #require(
      JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    // JSON consumers of `vetro --json` keep seeing a plain string.
    #expect(object["state"] as? String == "paused")
    let decoded = try IPCConstants.decoder.decode(VMInfo.self, from: data)
    #expect(decoded.id == info.id)
    #expect(decoded.state == .paused)

    var tampered = object
    tampered["state"] = "exploding"
    let bad = try JSONSerialization.data(withJSONObject: tampered)
    #expect(throws: DecodingError.self) {
      try IPCConstants.decoder.decode(VMInfo.self, from: bad)
    }
  }

  @Test func vmInfoOfflineIgnoresOtherProcesses() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VMStore(baseDirectory: dir)
    let config = try store.create(VMConfig.makeDefault(name: "Debian"))

    let idle = VMInfo(offline: config, store: store)
    #expect(idle.state == .stopped)

    let lock = try store.acquireLock(for: config.id)
    defer { lock.release() }
    // Same answer as Vetro.app gives: starting it is what reports the lock.
    let locked = VMInfo(offline: config, store: store)
    #expect(locked.state == .stopped)
  }

  // MARK: - DHCP batching

  @Test func dhcpResolverResolvesManyMACsFromOneLeasesRead() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let leasesURL = dir.appending(path: "leases")
    try Data(
      """
      {
      \tname=a
      \tip_address=192.168.64.3
      \thw_address=1,2,a4,b,c0,1,2
      \tlease=0x7fffffff
      }
      {
      \tname=b
      \tip_address=192.168.64.4
      \thw_address=1,a,b,c,d,e,f
      \tlease=0x7fffffff
      }
      {
      \tname=expired
      \tip_address=192.168.64.5
      \thw_address=1,11,22,33,44,55,66
      \tlease=0x10
      }
      """.utf8
    ).write(to: leasesURL)

    let macs = [
      "02:A4:0B:C0:01:02",  // keyed by the caller's spelling
      "0a:0b:0c:0d:0e:0f",
      "11:22:33:44:55:66",  // expired
      "de:ad:be:ef:00:01",  // unknown
      "not-a-mac",
    ]
    let resolved = DHCPResolver.ipAddresses(
      forMACs: macs,
      leasesPath: leasesURL.path,
      now: Date(timeIntervalSince1970: 1_000)
    )
    #expect(
      resolved == [
        "02:A4:0B:C0:01:02": "192.168.64.3",
        "0a:0b:0c:0d:0e:0f": "192.168.64.4",
      ]
    )
    // A missing leases file (non-default path: no ARP fallback) yields none.
    #expect(
      DHCPResolver.ipAddresses(
        forMACs: macs,
        leasesPath: dir.appending(path: "missing").path
      ).isEmpty
    )
    #expect(DHCPResolver.ipAddresses(forMACs: []).isEmpty)
  }

  @Test
  @MainActor
  func refreshIPAddressesClearsStoppedMachines() async throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VMStore(baseDirectory: dir)
    let a = VMRuntime(
      config: try store.create(VMConfig.makeDefault(name: "A")),
      store: store
    )
    let b = VMRuntime(
      config: try store.create(VMConfig.makeDefault(name: "B")),
      store: store
    )
    #expect(!a.isGuestUp)
    a.setStateForTesting(.paused)
    #expect(a.isGuestUp)
    a.setStateForTesting(.stopping)
    #expect(!a.isGuestUp)
    await VMRuntime.refreshIPAddresses([a, b])
    #expect(a.ipAddress == nil)
    #expect(b.ipAddress == nil)
  }

  // MARK: - OwnedFD

  @Test func ownedFDClosesUnlessReleased() {
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    do { _ = OwnedFD(pair[0]) }
    #expect(fcntl(pair[0], F_GETFD) == -1 && errno == EBADF)

    let kept = OwnedFD(pair[1]).release()
    #expect(kept == pair[1])
    #expect(fcntl(kept, F_GETFD) >= 0)
    Darwin.close(kept)

    do { _ = OwnedFD(-1) }  // never closes a negative descriptor
  }

  // MARK: - CLI helpers

  @Test func waitUntilHonorsConditionAndTimeout() {
    #expect(VetroCLI.waitUntil(timeout: .zero, every: .seconds(1)) { true })

    let start = ContinuousClock.now
    #expect(
      !VetroCLI.waitUntil(timeout: .milliseconds(120), every: .milliseconds(20))
      { false }
    )
    let elapsed = ContinuousClock.now - start
    #expect(elapsed >= .milliseconds(120) && elapsed < .seconds(2))

    // An interval longer than the timeout still returns at the deadline.
    let clampStart = ContinuousClock.now
    #expect(
      !VetroCLI.waitUntil(timeout: .milliseconds(50), every: .seconds(5)) {
        false
      }
    )
    #expect(ContinuousClock.now - clampStart < .seconds(1))

    var calls = 0
    #expect(
      VetroCLI.waitUntil(timeout: .seconds(2), every: .milliseconds(5)) {
        calls += 1
        return calls == 4
      }
    )
    #expect(calls == 4)
  }

  @Test func absolutePathExpandsTildeAndRelativePaths() {
    let home = FileManager.default.homeDirectoryForCurrentUser
      .standardizedFileURL.path
    #expect(VetroCLI.absolutePath("~/a/../b.iso") == "\(home)/b.iso")
    #expect(VetroCLI.absolutePath("/tmp/./x//y.iso") == "/tmp/x/y.iso")
    let cwd = FileManager.default.currentDirectoryPath
    #expect(
      VetroCLI.absolutePath("rel.iso")
        == URL(fileURLWithPath: cwd).appending(path: "rel.iso")
        .standardizedFileURL.path
    )
  }

  // MARK: - Commands without Vetro.app

  @Test @MainActor func pauseAndShellWithoutAppNameTheMachine() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VMStore(baseDirectory: dir)
    let cfg = try store.create(VMConfig.makeDefault(name: "Arch"))
    let run = { (command: CLICommand) in
      try VetroCLI.execute(
        CLIInvocation(command: command, json: true),
        store: store,
        client: IPCClient(socketURL: store.socketURL)
      )
    }
    let id = cfg.id.uuidString

    #expect(throws: VetroError.operation("Arch is not running")) {
      try run(.pause(identifier: id))
    }
    #expect(throws: VetroError.operation("Arch is not running")) {
      try run(.shell(identifier: id))
    }
    // A typo is reported as unknown, not as a machine that isn't running.
    let typos: [CLICommand] = [
      .pause(identifier: "Ach"), .shell(identifier: "Ach"),
    ]
    for command in typos {
      do {
        try run(command)
        Issue.record("\(command) should fail")
      } catch let error as VetroError {
        #expect(error != .operation("Ach is not running"))
      }
    }
  }

  @Test func stopWithoutAppReportsLockState() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VMStore(baseDirectory: dir)
    let cfg = try store.create(VMConfig.makeDefault(name: "Arch"))
    let stop = {
      try VetroCLI.stopVM(
        identifier: "Arch",
        force: true,
        store: store,
        client: IPCClient(socketURL: store.socketURL),
        json: true
      )
    }

    #expect(throws: VetroError.operation("Arch is not running")) {
      try stop()
    }
    let lock = try store.acquireLock(for: cfg.id)
    defer { lock.release() }
    #expect(
      throws: VetroError.inUse("Arch")
    ) { try stop() }
    #expect(
      VetroError.inUse("Arch").localizedDescription
        == "Arch is in use by another process"
    )
  }

  @Test func stopWithoutAppDiscardsSavedStateOnlyWhenForced() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VMStore(baseDirectory: dir)
    let cfg = try store.create(VMConfig.makeDefault(name: "Arch"))
    try Data("memory".utf8).write(to: store.savedStateURL(for: cfg.id))
    let stop = { (force: Bool) in
      try VetroCLI.stopVM(
        identifier: "Arch",
        force: force,
        store: store,
        client: IPCClient(socketURL: store.socketURL),
        json: true
      )
    }

    #expect(throws: VetroError.self) { try stop(false) }
    #expect(store.hasSavedState(id: cfg.id))
    try stop(true)
    #expect(!store.hasSavedState(id: cfg.id))
  }
}
