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

  @Test func vmInfoOfflineReflectsExternalLock() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VMStore(baseDirectory: dir)
    let config = try store.create(VMConfig.makeDefault(name: "Debian"))

    let idle = VMInfo(offline: config, store: store)
    #expect(idle.state == .stopped)
    #expect(!idle.runningExternally)

    let lock = try store.acquireLock(for: config.id)
    defer { lock.release() }
    let locked = VMInfo(offline: config, store: store)
    #expect(locked.state == .running)
    #expect(locked.runningExternally)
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
    // Single-MAC entry point agrees with the batch.
    #expect(
      DHCPResolver.ipAddress(
        forMAC: "0a:0b:0c:0d:0e:0f",
        leasesPath: leasesURL.path,
        now: Date(timeIntervalSince1970: 1_000)
      ) == "192.168.64.4"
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

  // MARK: - Serial console local client

  @Test func serialConsoleLocalClientStreamsAndReleasesOnClose() throws {
    let console = try SerialConsole()
    defer { console.close() }

    let fd = try console.attachLocalClient()
    // The console stays exclusive while the local client is attached.
    #expect(throws: VetroError.self) { try console.attachLocalClient() }

    let flags = fcntl(fd, F_GETFD)
    #expect(flags >= 0 && (flags & FD_CLOEXEC) != 0)

    // Wait for the background bridge to attach, then guest output flows.
    var tv = timeval(tv_sec: 2, tv_usec: 0)
    _ = setsockopt(
      fd,
      SOL_SOCKET,
      SO_RCVTIMEO,
      &tv,
      socklen_t(MemoryLayout<timeval>.size)
    )
    var received = Data()
    let deadline = ContinuousClock.now + .seconds(3)
    var buf = [UInt8](repeating: 0, count: 256)
    while !String(decoding: received, as: UTF8.self).contains("hello"),
      ContinuousClock.now < deadline
    {
      console.writeGuestTestOutput(Data("hello\n".utf8))
      var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      if poll(&pfd, 1, 100) > 0 {
        let n = POSIXIO.read(fd: fd, into: &buf)
        if n > 0 { received.append(contentsOf: buf[0..<n]) }
      }
    }
    #expect(String(decoding: received, as: UTF8.self).contains("hello"))

    // Closing our end ends the bridge and frees the reservation.
    Darwin.close(fd)
    let freed = VetroCLI.waitUntil(
      timeout: .seconds(3),
      every: .milliseconds(20)
    ) {
      guard (try? console.reserveClient()) != nil else { return false }
      console.releaseReservation()
      return true
    }
    #expect(freed)
  }

  @Test func serialConsoleLocalClientRefusedAfterClose() throws {
    let console = try SerialConsole()
    console.close()
    #expect(throws: VetroError.self) { try console.attachLocalClient() }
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

  // MARK: - vetro stop (standalone lock holder)

  /// Fake `vetro run` process: records signals and, optionally, drops its
  /// lock after a given signal.
  private final class FakeHolder: @unchecked Sendable {
    var pid: pid_t? = 424_242
    var isVetro = true
    var releasesOn: Int32?
    var signals: [Int32] = []

    func control() -> VetroCLI.LockHolderControl {
      VetroCLI.LockHolderControl(
        holderPID: { _ in self.pid },
        isStandaloneVetro: { _ in self.isVetro },
        signal: { _, sig in
          self.signals.append(sig)
          if sig == self.releasesOn { self.pid = nil }
          return 0
        },
        forceGrace: .milliseconds(100),
        killGrace: .milliseconds(100)
      )
    }
  }

  private func stop(
    _ holder: FakeHolder,
    force: Bool,
    store: VMStore
  ) throws {
    try VetroCLI.stopVM(
      identifier: "Arch",
      force: force,
      store: store,
      client: IPCClient(socketURL: store.socketURL),
      json: true,
      holder: holder.control()
    )
  }

  @Test func stopStandaloneSignalsAndEscalates() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VMStore(baseDirectory: dir)
    _ = try store.create(VMConfig.makeDefault(name: "Arch"))

    // Not running at all.
    let idle = FakeHolder()
    idle.pid = nil
    #expect(throws: VetroError.operation("'Arch' is not running")) {
      try stop(idle, force: false, store: store)
    }
    #expect(idle.signals.isEmpty)

    // Locked by something that is not a standalone vetro: never signalled.
    let foreign = FakeHolder()
    foreign.isVetro = false
    #expect(throws: VetroError.self) {
      try stop(foreign, force: true, store: store)
    }
    #expect(foreign.signals.isEmpty)

    // Our own PID or launchd are never signalled either.
    for pid in [getpid(), 1] {
      let unsafe = FakeHolder()
      unsafe.pid = pid
      #expect(throws: VetroError.self) {
        try stop(unsafe, force: true, store: store)
      }
      #expect(unsafe.signals.isEmpty)
    }

    // Graceful stop sends SIGTERM once and does not wait.
    let graceful = FakeHolder()
    try stop(graceful, force: false, store: store)
    #expect(graceful.signals == [SIGTERM])

    // Forced stop: SIGUSR1 suffices when the runner powers off in time.
    let cooperative = FakeHolder()
    cooperative.releasesOn = SIGUSR1
    try stop(cooperative, force: true, store: store)
    #expect(cooperative.signals == [SIGUSR1])

    // Escalates to SIGKILL when the runner hangs.
    let hung = FakeHolder()
    hung.releasesOn = SIGKILL
    try stop(hung, force: true, store: store)
    #expect(hung.signals == [SIGUSR1, SIGKILL])

    // Reports failure if even SIGKILL leaves the lock held.
    let stuck = FakeHolder()
    #expect(throws: VetroError.self) {
      try stop(stuck, force: true, store: store)
    }
    #expect(stuck.signals == [SIGUSR1, SIGKILL])
  }
}
