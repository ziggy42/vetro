import Darwin
import Foundation
import Testing

@testable import VetroCLI
@testable import VetroCore

@Suite("IPC & CLI")
struct IPCAndCLITests {
  private func makeShortTempDir() throws -> URL {
    let tag = String(UUID().uuidString.prefix(8))
    let dir = URL(fileURLWithPath: "/tmp/vt-\(tag)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true
    )
    return dir
  }

  @Test
  @MainActor
  func ipcRefusesLifecycleChangesWhileQuitting() async throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VMStore(baseDirectory: dir)
    var input = VMConfig.makeDefault(name: "Quitter")
    input.diskSizeGiB = 10
    _ = try store.create(input)
    let manager = VMManager(store: store)
    let server = IPCServer(manager: manager)
    try server.start()
    defer { server.stop() }
    let client = IPCClient(socketURL: store.socketURL)

    manager.isQuitting = true
    let start = try await Task.detached {
      try #require(
        try client.sendIfRunning(
          IPCRequest(command: .start, identifier: "Quitter")
        )
      )
    }.value
    #expect(!start.ok)
    #expect(start.error == "Vetro is quitting")
    let list = try await Task.detached {
      try #require(try client.sendIfRunning(IPCRequest(command: .list)))
    }.value
    #expect(list.ok)
  }

  @Test
  @MainActor
  func ipcListCreateInfoAndDeleteRoundTrip() async throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let isoURL = dir.appendingPathComponent("linux-arm64.iso")
    try Data(repeating: 0, count: 128).write(to: isoURL)

    let store = VMStore(baseDirectory: dir)
    let manager = VMManager(store: store)
    let server = IPCServer(manager: manager)
    try server.start()
    defer { server.stop() }

    // Socket file exists with strict 0600 permissions.
    let attrs = try FileManager.default.attributesOfItem(
      atPath: store.socketURL.path
    )
    #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

    let client = IPCClient(socketURL: store.socketURL)

    // Initial list over single-connect sendIfRunning is empty.
    let emptyResp = try await Task.detached {
      try #require(try client.sendIfRunning(IPCRequest(command: .list)))
    }.value
    #expect(emptyResp.ok)
    #expect(emptyResp.vms?.isEmpty == true)

    // Create VM directly via VMStore and sync VMManager over IPC `.refresh`.
    let params = CreateVMParams(
      name: "Agent Box",
      emoji: "🤖",
      isoPath: isoURL.path,
      cpuCount: 2,
      memoryGiB: 2,
      diskSizeGiB: 10,
      clipboardSharing: false,
      networkMode: NetworkMode.none
    )
    let createdConfig = try store.create(try params.makeConfig())
    let refreshCreate = try await Task.detached {
      try #require(try client.sendIfRunning(IPCRequest(command: .refresh)))
    }.value
    #expect(refreshCreate.ok)
    #expect(manager.vms.count == 1)

    // Info by case-insensitive name.
    let infoByName = try await Task.detached {
      try #require(
        try client.sendIfRunning(
          IPCRequest(command: .info, identifier: "agent box")))
    }.value
    #expect(infoByName.ok)
    #expect(infoByName.vm?.id == createdConfig.id)
    #expect(infoByName.vm?.emoji == "🤖")
    #expect(infoByName.vm?.networkMode == NetworkMode.none)

    // Info by UUID.
    let infoByID = try await Task.detached {
      try #require(
        try client.sendIfRunning(
          IPCRequest(command: .info, identifier: createdConfig.id.uuidString)
        ))
    }.value
    #expect(infoByID.ok)
    #expect(infoByID.vm?.name == "Agent Box")

    // Eject ISO via IPC `.ejectISO`.
    let ejectResp = try await Task.detached {
      try #require(
        try client.sendIfRunning(
          IPCRequest(command: .ejectISO, identifier: "Agent Box")))
    }.value
    #expect(ejectResp.ok)
    #expect(ejectResp.vm?.isoPath == nil)

    // Disk edit (`vetro set`) synced into existing stopped VMRuntime on `.refresh`.
    let updateParams = UpdateVMParams(
      name: "Agent Box 2",
      clipboardSharing: true,
      networkMode: .nat,
      audioOutputEnabled: false
    )
    let editedConfig = try updateParams.apply(
      to: try store.load(id: createdConfig.id)
    )
    try store.save(editedConfig)
    let refreshUpdate = try await Task.detached {
      try #require(try client.sendIfRunning(IPCRequest(command: .refresh)))
    }.value
    #expect(refreshUpdate.ok)

    let updatedResp = try await Task.detached {
      try #require(
        try client.sendIfRunning(
          IPCRequest(command: .info, identifier: "Agent Box 2")))
    }.value
    let updatedVM = try #require(updatedResp.vm)
    #expect(updatedVM.name == "Agent Box 2")
    #expect(updatedVM.clipboardSharing)
    #expect(updatedVM.networkMode == .nat)
    #expect(!updatedVM.audioOutputEnabled)

    // Delete via VMStore and sync over `.refresh`.
    try store.delete(id: createdConfig.id)
    let refreshDelete = try await Task.detached {
      try #require(try client.sendIfRunning(IPCRequest(command: .refresh)))
    }.value
    #expect(refreshDelete.ok)
    #expect(manager.vms.isEmpty)

    // Stop unlinks socket cleanly and sendIfRunning returns nil.
    server.stop()
    #expect(!FileManager.default.fileExists(atPath: store.socketURL.path))
    let offlineResp = try await Task.detached {
      try client.sendIfRunning(IPCRequest(command: .list))
    }.value
    #expect(offlineResp == nil)
  }

  @Test
  @MainActor
  func ipcCleansUpStaleSocketFile() async throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = VMStore(baseDirectory: dir)
    try store.ensureDirectories()

    // Create a genuine stale AF_UNIX socket file (bound and closed).
    let staleFD = socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(staleFD >= 0)
    var addr = try IPCSocketIO.makeUnixAddress(path: store.socketURL.path)
    let bound = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        bind(staleFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    #expect(bound == 0)
    Darwin.close(staleFD)

    let manager = VMManager(store: store)
    let server = IPCServer(manager: manager)
    try server.start()
    defer { server.stop() }

    let client = IPCClient(socketURL: store.socketURL)
    let resp = try await Task.detached {
      try #require(try client.sendIfRunning(IPCRequest(command: .list)))
    }.value
    #expect(resp.ok)
  }

  @Test
  @MainActor
  func ipcRefusesToReplaceNonSocketAtSocketPath() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = VMStore(baseDirectory: dir)
    try store.ensureDirectories()
    try Data("precious".utf8).write(to: store.socketURL)

    let manager = VMManager(store: store)
    let server = IPCServer(manager: manager)
    #expect(throws: VetroError.self) {
      try server.start()
    }
    // Existing non-socket file must remain untouched.
    #expect(try Data(contentsOf: store.socketURL) == Data("precious".utf8))

    // The failed start released app.lock: once the path is clear, a fresh
    // server binds without reporting another running instance.
    try FileManager.default.removeItem(at: store.socketURL)
    let retry = IPCServer(manager: manager)
    try retry.start()
    #expect(retry.socketURL == store.socketURL)
    retry.stop()
  }

  @Test func ipcTotalDeadlineDefeatsSlowloris() throws {
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    let readerFD = pair[0]
    let writerFD = pair[1]
    defer {
      Darwin.close(readerFD)
      Darwin.close(writerFD)
    }

    // Drip 1 byte every 250ms (well below a per-read 5s timeout, but exceeding
    // the 1-second total wall-clock deadline).
    let writerDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      var byte: UInt8 = 0x7B  // '{'
      for _ in 0..<8 {
        _ = Darwin.write(writerFD, &byte, 1)
        usleep(250_000)
      }
      writerDone.signal()
    }

    #expect(throws: VetroError.self) {
      _ = try IPCSocketIO.readLineWithRemainder(
        fd: readerFD,
        maxBytes: 1_024,
        timeoutSeconds: 1
      )
    }
    _ = writerDone.wait(timeout: .now() + 3)
  }

  @Test
  @MainActor
  func ipcRejectsUnauthorizedPeerUID() async throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = VMStore(baseDirectory: dir)
    let manager = VMManager(store: store)
    let server = IPCServer(
      manager: manager,
      socketURL: store.socketURL,
      peerValidator: { _ in false }
    )
    try server.start()
    defer { server.stop() }

    let client = IPCClient(socketURL: store.socketURL)
    do {
      let resp = try await Task.detached {
        try #require(try client.sendIfRunning(IPCRequest(command: .list)))
      }.value
      #expect(!resp.ok)
      #expect(resp.error?.contains("unauthorized") == true)
    } catch VetroError.ipcError(let message) {
      // Server may reject and close the socket before the client finishes
      // writing its request, yielding Broken pipe / Connection reset / EOF.
      let expectedClose =
        message.contains("Broken pipe")
        || message.contains("Connection reset")
        || message.contains("closed")
      #expect(expectedClose, "Unexpected IPC error: \(message)")
    }
  }

  @Test
  @MainActor
  func ipcRejectsOversizedPayload() async throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = VMStore(baseDirectory: dir)
    let manager = VMManager(store: store)
    let server = IPCServer(
      manager: manager,
      socketURL: store.socketURL,
      maxPayloadBytes: 128
    )
    try server.start()
    defer { server.stop() }

    let client = IPCClient(socketURL: store.socketURL)
    let resp = try await Task.detached {
      try #require(
        try client.sendIfRunning(
          IPCRequest(
            command: .info,
            identifier: String(repeating: "a", count: 256)
          )
        ))
    }.value
    #expect(!resp.ok)
    #expect(resp.error?.contains("exceeds maximum size") == true)

    // Server remains healthy for subsequent valid requests.
    let okResp = try await Task.detached {
      try #require(try client.sendIfRunning(IPCRequest(command: .list)))
    }.value
    #expect(okResp.ok)
  }

  @Test
  @MainActor
  func resolveVMRejectsAmbiguousNames() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = VMStore(baseDirectory: dir)
    let first = VMRuntime(
      config: VMConfig.makeDefault(name: "Box"), store: store)
    let second = VMRuntime(
      config: VMConfig.makeDefault(name: "Box"),
      store: store
    )
    let list = [first, second]

    #expect(throws: VetroError.ambiguousVMName("Box")) {
      _ = try VMStore.resolveVM(identifier: "Box", in: list)
    }
    let resolvedFirst = try VMStore.resolveVM(
      identifier: first.id.uuidString,
      in: list
    )
    #expect(resolvedFirst.id == first.id)
    let resolvedSecond = try VMStore.resolveVM(
      identifier: second.id.uuidString,
      in: list
    )
    #expect(resolvedSecond.id == second.id)
  }

  @Test
  @MainActor
  func resolveVMByUniqueEmojiAndRejectsDuplicateEmoji() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = VMStore(baseDirectory: dir)
    let manager = VMManager(store: store)
    let fox = try manager.createVM(
      VMConfig.makeDefault(name: "Browser", emoji: "🦊")
    )
    _ = try manager.createVM(
      VMConfig.makeDefault(name: "Linux A", emoji: "🐧")
    )
    _ = try manager.createVM(
      VMConfig.makeDefault(name: "Linux B", emoji: "🐧")
    )

    let resolvedFox = try VMStore.resolveVM(identifier: "🦊", in: manager.vms)
    #expect(resolvedFox.id == fox.id)

    let configs = try store.loadAll()
    let resolvedFoxConfig = try VMStore.resolveConfig(
      identifier: "🦊",
      in: configs
    )
    #expect(resolvedFoxConfig.id == fox.id)

    #expect(throws: VetroError.ambiguousVMName("🐧")) {
      _ = try VMStore.resolveVM(identifier: "🐧", in: manager.vms)
    }
    #expect(throws: VetroError.ambiguousVMName("🐧")) {
      _ = try VMStore.resolveConfig(identifier: "🐧", in: configs)
    }
  }

  @Test func versionDocsURLAndUsageText() {
    #expect(
      VetroVersion.docsURL.hasSuffix(
        "/blob/v\(VetroVersion.current)/docs/README.md"
      )
    )
    #expect(CLIParser.usageText.contains("Docs: \(VetroVersion.docsURL)"))
  }

  @Test func cliParserTreatsOptionValuesLiterally() throws {
    let dashH = try CLIParser.parse(["set", "myvm", "--name", "-h"])
    #expect(
      dashH
        == CLIInvocation(
          command: .set(identifier: "myvm", params: UpdateVMParams(name: "-h")),
          json: false
        )
    )

    let dashJSON = try CLIParser.parse(["set", "myvm", "--name", "--json"])
    #expect(
      dashJSON
        == CLIInvocation(
          command: .set(
            identifier: "myvm",
            params: UpdateVMParams(name: "--json")
          ),
          json: false
        )
    )

    let dashVWithJSON = try CLIParser.parse([
      "set", "myvm", "--name", "-V", "--json",
    ])
    #expect(
      dashVWithJSON
        == CLIInvocation(
          command: .set(identifier: "myvm", params: UpdateVMParams(name: "-V")),
          json: true
        )
    )

    let createFlagLikeValue = try CLIParser.parse([
      "create", "myvm", "--iso", "/tmp/--help.iso", "--emoji", "-h",
    ])
    #expect(
      createFlagLikeValue
        == CLIInvocation(
          command: .create(
            CreateVMParams(
              name: "myvm",
              emoji: "-h",
              isoPath: "/tmp/--help.iso",
              clipboardSharing: false,
              networkMode: .nat
            )
          ),
          json: false
        )
    )
  }

  @Test func cliParserParsesAllSubcommandsAndFlags() throws {
    #expect(
      try CLIParser.parse([]) == CLIInvocation(command: .help, json: false))
    #expect(
      try CLIParser.parse(["--help"])
        == CLIInvocation(command: .help, json: false)
    )
    #expect(VetroVersion.current == "0.0.3")
    #expect(
      try CLIParser.parse(["--version"])
        == CLIInvocation(command: .version, json: false)
    )
    #expect(
      try CLIParser.parse(["-V"])
        == CLIInvocation(command: .version, json: false)
    )
    #expect(
      try CLIParser.parse(["--version", "--json"])
        == CLIInvocation(command: .version, json: true)
    )
    #expect(CLIParser.usageText.contains("--version"))
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse(["--version", "extra"])
    }
    #expect(
      try CLIParser.parse(["list", "--json"])
        == CLIInvocation(command: .list, json: true)
    )
    #expect(
      try CLIParser.parse(["--json", "info", "Ubuntu"])
        == CLIInvocation(command: .info(identifier: "Ubuntu"), json: true)
    )
    #expect(
      try CLIParser.parse(["start", "Ubuntu"])
        == CLIInvocation(command: .start(identifier: "Ubuntu"), json: false)
    )
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse(["run", "Ubuntu"])
    }
    #expect(
      try CLIParser.parse(["shell", "🐧"])
        == CLIInvocation(command: .shell(identifier: "🐧"), json: false)
    )
    #expect(
      try CLIParser.parse(["shell", "--help"])
        == CLIInvocation(command: .shellHelp, json: false)
    )
    #expect(
      try CLIParser.parse(["help", "shell"])
        == CLIInvocation(command: .shellHelp, json: false)
    )
    #expect(CLIParser.shellUsageText.contains("serial-getty@hvc0"))
    #expect(
      try CLIParser.parse(["pause", "Ubuntu"])
        == CLIInvocation(command: .pause(identifier: "Ubuntu"), json: false)
    )
    #expect(
      try CLIParser.parse(["resume", "Ubuntu"])
        == CLIInvocation(command: .resume(identifier: "Ubuntu"), json: false)
    )
    #expect(
      try CLIParser.parse(["stop", "Ubuntu", "--force"])
        == CLIInvocation(
          command: .stop(identifier: "Ubuntu", force: true),
          json: false
        )
    )
    #expect(
      try CLIParser.parse(["delete", "Ubuntu", "--yes", "--json"])
        == CLIInvocation(
          command: .delete(identifier: "Ubuntu", confirmed: true),
          json: true
        )
    )

    #expect(
      try CLIParser.parse(["clone", "Base"])
        == CLIInvocation(
          command: .clone(identifier: "Base", name: nil),
          json: false
        )
    )
    #expect(
      try CLIParser.parse(["clone", "Base", "--name", "Task 1", "--json"])
        == CLIInvocation(
          command: .clone(identifier: "Base", name: "Task 1"),
          json: true
        )
    )
    #expect(throws: CLIUsageError.self) {
      try CLIParser.parse(["clone", "--name", "Task 1"])
    }

    let created = try CLIParser.parse([
      "create", "Dev",
      "--iso", "/tmp/ubuntu.iso",
      "--emoji", "🛠️",
      "--cpus", "6",
      "--memory", "8",
      "--disk", "60",
      "--offline",
      "--clipboard",
      "--json",
    ])
    #expect(created.json)
    #expect(
      created.command
        == .create(
          CreateVMParams(
            name: "Dev",
            emoji: "🛠️",
            isoPath: "/tmp/ubuntu.iso",
            cpuCount: 6,
            memoryGiB: 8,
            diskSizeGiB: 60,
            clipboardSharing: true,
            networkMode: NetworkMode.none
          )
        )
    )

    // Usage errors.
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse(["create", "MissingISO"])
    }
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse([
        "create", "Bad", "--iso", "/a.iso", "--cpus", "x",
      ])
    }
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse(["bogus"])
    }
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse(["shell"])
    }
  }

  @Test func dhcpResolverParsesLeasesAndNormalizedMACs() {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let leases = """
      {
      \tname=old-ubuntu
      \tip_address=192.168.64.2
      \thw_address=1,2,a4,b,c0,1,2
      \tlease=0x684e0000
      }
      {
      \tname=ubuntu-active
      \tip_address=192.168.64.9
      \thw_address=1,2,a4,b,c0,1,2
      \tlease=0x68600000
      }
      {
      \tname=colon-format
      \tip_address=192.168.64.12
      \thw_address=1,0a:b:0c:d:0e:f
      \tlease=0x68600000
      }
      {
      \tname=expired
      \tip_address=192.168.64.99
      \thw_address=1,aa,bb,cc,dd,ee,ff
      \tlease=0x50000000
      }
      {
      \tname=bad-ip
      \tip_address=192.168.64.2;evil
      \thw_address=1,cc,dd,ee,ff,00,11
      \tlease=0x68600000
      }
      """

    // The very first block counts (real dhcpd_leases files start with `{`).
    #expect(
      DHCPResolver.parseLeases(
        "{\n\tip_address=192.168.64.7\n\thw_address=1,2,a4,b,c0,1,2\n}",
        now: now
      )["02:a4:0b:c0:01:02"] == "192.168.64.7"
    )
    // Picks latest non-expired lease and normalizes stripped leading zeroes.
    #expect(
      DHCPResolver.parseLeases(leases, now: now)["02:a4:0b:c0:01:02"]
        == "192.168.64.9"
    )
    // Handles colon-delimited macOS hw_address format too.
    #expect(
      DHCPResolver.parseLeases(leases, now: now)["0a:0b:0c:0d:0e:0f"]
        == "192.168.64.12"
    )
    // Rejects invalid IPv4 strings, expired leases, and missing MACs.
    #expect(
      DHCPResolver.parseLeases(leases, now: now)["cc:dd:ee:ff:00:11"] == nil
    )
    #expect(
      DHCPResolver.parseLeases(leases, now: now)["aa:bb:cc:dd:ee:ff"] == nil
    )
    #expect(
      DHCPResolver.parseLeases(leases, now: now)["11:22:33:44:55:66"] == nil
    )
  }

  @Test func dhcpResolverParsesARPTableAndRejectsMalformedBuffers() {
    func makeARPEntry(ip: String, ifName: String, mac: [UInt8]) -> Data {
      var sin = sockaddr_in()
      sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      sin.sin_family = sa_family_t(AF_INET)
      _ = ip.withCString { inet_pton(AF_INET, $0, &sin.sin_addr) }

      let nameBytes = Array(ifName.utf8)
      let sdlHeader = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8
      let sdlLen = sdlHeader + nameBytes.count + mac.count
      var sdlBytes = [UInt8](repeating: 0, count: (sdlLen + 3) & ~3)
      sdlBytes[0] = UInt8(sdlLen)
      sdlBytes[1] = UInt8(AF_LINK)
      sdlBytes[5] = UInt8(nameBytes.count)
      sdlBytes[6] = UInt8(mac.count)
      for (i, b) in nameBytes.enumerated() { sdlBytes[sdlHeader + i] = b }
      for (i, b) in mac.enumerated() {
        sdlBytes[sdlHeader + nameBytes.count + i] = b
      }

      let sinStep = (MemoryLayout<sockaddr_in>.size + 3) & ~3
      let totalLen = MemoryLayout<rt_msghdr>.size + sinStep + sdlBytes.count
      var rtm = rt_msghdr()
      rtm.rtm_msglen = UInt16(totalLen)
      rtm.rtm_addrs = RTA_DST | RTA_GATEWAY

      var out = Data()
      withUnsafeBytes(of: &rtm) { out.append(contentsOf: $0) }
      withUnsafeBytes(of: &sin) { out.append(contentsOf: $0) }
      if sinStep > MemoryLayout<sockaddr_in>.size {
        out.append(
          contentsOf: [UInt8](
            repeating: 0,
            count: sinStep - MemoryLayout<sockaddr_in>.size
          )
        )
      }
      out.append(contentsOf: sdlBytes)
      return out
    }

    var table = Data()
    table.append(
      makeARPEntry(
        ip: "192.168.64.2",
        ifName: "bridge100",
        mac: [0x02, 0x11, 0x22, 0x33, 0x44, 0x55]
      )
    )
    table.append(
      makeARPEntry(
        ip: "192.168.64.9",
        ifName: "bridge100",
        mac: [0xBA, 0x0B, 0xEA, 0x31, 0xCE, 0x94]
      )
    )

    #expect(
      DHCPResolver.parseARPTable(table)["ba:0b:ea:31:ce:94"]
        == "192.168.64.9"
    )
    #expect(
      DHCPResolver.parseARPTable(table)["02:11:22:33:44:55"]
        == "192.168.64.2"
    )
    #expect(
      DHCPResolver.parseARPTable(table)["ff:ee:dd:cc:bb:aa"] == nil
    )

    // Whole-table parse maps every entry; a later duplicate MAC never
    // overrides the first.
    var withDuplicate = table
    withDuplicate.append(
      makeARPEntry(
        ip: "192.168.64.77",
        ifName: "bridge100",
        mac: [0xBA, 0x0B, 0xEA, 0x31, 0xCE, 0x94]
      )
    )
    #expect(
      DHCPResolver.parseARPTable(withDuplicate)
        == [
          "02:11:22:33:44:55": "192.168.64.2",
          "ba:0b:ea:31:ce:94": "192.168.64.9",
        ]
    )

    // Truncated or zero-length routing headers must fail safely without traps.
    #expect(
      DHCPResolver.parseARPTable(Data([0x00, 0x00, 0x01, 0x02])).isEmpty
    )
    #expect(
      DHCPResolver.parseARPTable(
        table.prefix(MemoryLayout<rt_msghdr>.size + 8)
      ).isEmpty
    )
  }

  @Test func serialConsoleEnforces0600PermissionsAndExclusiveReservation()
    throws
  {
    let console = try SerialConsole()
    defer { console.close() }

    // Slave PTY device must be restricted to 0600 (owner read/write only).
    let attrs = try FileManager.default.attributesOfItem(
      atPath: console.slavePath
    )
    #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

    try console.reserveClient()
    do {
      try console.reserveClient()
      Issue.record("expected duplicate console reservation to throw")
    } catch let error as VetroError {
      #expect(!error.localizedDescription.contains("IPC error:"))
    }
    console.releaseReservation()
    try console.reserveClient()
    console.releaseReservation()
  }

  @Test
  @MainActor
  func ipcOpenConsoleServerErrorDoesNotPrefixIPCError() async throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = VMStore(baseDirectory: dir)
    let manager = VMManager(store: store)
    let server = IPCServer(manager: manager)
    try server.start()
    defer { server.stop() }

    let client = IPCClient(socketURL: store.socketURL)
    do {
      let console = try await Task.detached {
        try client.openConsole(identifier: "nonexistent")
      }.value
      if let console { Darwin.close(console.fd) }
      Issue.record("expected openConsole to fail for nonexistent machine")
    } catch let error as VetroError {
      let msg = error.localizedDescription
      #expect(msg.contains("nonexistent"))
      #expect(!msg.contains("IPC error:"))
    }
  }

  @Test func serialConsoleStreamsBufferedOutputAndHandshakeRemainder() throws {
    let console = try SerialConsole()
    defer { console.close() }

    // Write guest output (including a stale DSR query) before any client
    // attaches so it lands in recentOutput; replay must strip `\e[6n`.
    let expectedBanner = Data("\u{1B}[6nubuntu login: ".utf8)
    console.writeGuestTestOutput(expectedBanner)
    usleep(50_000)

    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    let serverSide = pair[0]
    let clientSide = pair[1]
    defer { Darwin.close(clientSide) }

    // Simulate server sending JSON handshake line while console is reserved
    // (before activating bridgeReservedClient -> zero interleaving!).
    try console.reserveClient()
    let handshake = try VMStore.makeEncoder().encode(
      IPCResponse(ok: true, message: "Connected")
    )
    try IPCSocketIO.writeLine(fd: serverSide, data: handshake)

    let bridgeDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      console.bridgeReservedClient(fd: serverSide)
      Darwin.close(serverSide)
      bridgeDone.signal()
    }

    // Wait briefly so buffered output coalesces behind the JSON line in kernel
    // buffer, then verify readLineWithRemainder preserves every byte cleanly.
    usleep(50_000)
    let (line, remainder) = try IPCSocketIO.readLineWithRemainder(
      fd: clientSide,
      maxBytes: IPCConstants.maxPayloadBytes
    )
    let decoded = try VMStore.makeDecoder().decode(
      IPCResponse.self,
      from: line
    )
    #expect(decoded.ok)

    var received = remainder
    let expectedVisible = "ubuntu login: "
    if received.count < expectedVisible.utf8.count {
      var buf = [UInt8](repeating: 0, count: 256)
      let n = buf.withUnsafeMutableBytes { raw -> Int in
        guard let base = raw.baseAddress else { return -1 }
        return Darwin.read(clientSide, base, raw.count)
      }
      if n > 0 {
        received.append(contentsOf: buf[0..<n])
      }
    }
    #expect(String(decoding: received, as: UTF8.self) == expectedVisible)

    // Live output after attach preserves `\e[6n` so `agetty` / `resize` can
    // measure real terminal dimensions.
    let liveDSR = Data("\u{1B}[6n".utf8)
    console.writeGuestTestOutput(liveDSR)
    usleep(50_000)
    var liveBuf = [UInt8](repeating: 0, count: 64)
    let liveRead = liveBuf.withUnsafeMutableBytes { raw -> Int in
      guard let base = raw.baseAddress else { return -1 }
      return Darwin.read(clientSide, base, raw.count)
    }
    #expect(liveRead == liveDSR.count)
    #expect(Data(liveBuf[0..<max(0, liveRead)]) == liveDSR)

    // Close client side and confirm bridge exits cleanly through drain barrier.
    _ = Darwin.shutdown(clientSide, SHUT_RDWR)
    #expect(bridgeDone.wait(timeout: .now() + 2) == .success)
  }

  @Test func terminalSanitizerStripsDangerousEscapesAndPreservesUTF8() {
    var liveSanitizer = TerminalOutputSanitizer(stripDeviceQueries: false)
    var replaySanitizer = TerminalOutputSanitizer(stripDeviceQueries: true)

    // Preserves normal SGR colors, cursor controls, and UTF-8 emoji whose
    // continuation bytes include 0x9F and 0x90 (🐧 = F0 9F 90 A7).
    let safeInput = Array(
      "\u{1B}[32m🐧 Ubuntu Café ©2026 20° £5\u{1B}[0m\r\n\u{1B}[2J\u{1B}[H"
        .utf8
    )
    #expect(liveSanitizer.sanitize(safeInput) == safeInput)
    #expect(replaySanitizer.sanitize(safeInput) == safeInput)

    // UTF-8 2-byte C1 controls (0xC2 0x80..0x9F) are blocked even when split
    // across chunk boundaries, while valid Latin-1 UTF-8 (© = 0xC2 0xA9) passes
    // through intact across chunk boundaries.
    var c1Sanitizer = TerminalOutputSanitizer(stripDeviceQueries: false)
    let c1Chunks: [[UInt8]] = [
      [UInt8(ascii: "A"), 0xC2],  // split UTF-8 C1 OSC (C2 9D)
      [0x9D] + Array("52;c;cHdu".utf8) + [0xC2],  // split UTF-8 ST (C2 9C)
      [0x9C, UInt8(ascii: "B"), 0xC2],  // split UTF-8 C1 CSI XTWINOPS (C2 9B)
      [0x9B] + Array("8;50;100t".utf8) + [0xC2, 0x9B] + Array("32m".utf8),
      [0xC2, 0x90] + Array("dcs-payload".utf8) + [0x07],  // UTF-8 C1 DCS
      [0xC2, 0x85, 0xC2],  // NEL dropped; split © (C2 A9)
      [0xA9, UInt8(ascii: "Z")],
    ]
    let c1Result = c1Chunks.flatMap { c1Sanitizer.sanitize($0) }
    #expect(String(decoding: c1Result, as: UTF8.self) == "AB\u{1B}[32m©Z")

    // Live mode allows CSI DSR (`\e[6n`, `\e[?6n`) and DA (`\e[c`) for
    // `agetty`/`resize`/`vim`, while replay mode strips them to prevent ghost
    // CPR replies on reconnect.
    let deviceQueries: [[UInt8]] = [
      Array("ok\u{1B}[5n\u{1B}[6".utf8),
      Array("n\u{1B}[?6n\u{1B}[c\u{1B}[>c!".utf8),
    ]
    var liveQueryOut: [UInt8] = []
    var replayQueryOut: [UInt8] = []
    for part in deviceQueries {
      liveQueryOut.append(contentsOf: liveSanitizer.sanitize(part))
      replayQueryOut.append(contentsOf: replaySanitizer.sanitize(part))
    }
    #expect(
      String(decoding: liveQueryOut, as: UTF8.self)
        == "ok\u{1B}[5n\u{1B}[6n\u{1B}[?6n\u{1B}[c\u{1B}[>c!"
    )
    #expect(String(decoding: replayQueryOut, as: UTF8.self) == "ok!")

    // Both live and replay modes strip OSC 52/1337, DCS, APC, XTWINOPS, and
    // ENQ even when split across arbitrary chunk boundaries.
    let attackParts: [[UInt8]] = [
      Array("hi\u{05}".utf8),
      Array("\u{1B}]52;c;cHdu".utf8),
      Array("ZWQ=\u{07}mid".utf8),
      Array("\u{1B}]52;c;?\u{1B}\\".utf8),
      Array("\u{1B}]1337;SetUserVar=x=1\u{07}".utf8),
      Array("\u{1B}P$q\"q\u{1B}\\".utf8),
      Array("\u{1B}_Gf=32;AAAA\u{1B}\\".utf8),
      Array("\u{1B}[21t".utf8),
      Array("bye".utf8),
    ]
    var liveOut: [UInt8] = []
    var replayOut: [UInt8] = []
    for part in attackParts {
      liveOut.append(contentsOf: liveSanitizer.sanitize(part))
      replayOut.append(contentsOf: replaySanitizer.sanitize(part))
    }
    #expect(String(decoding: liveOut, as: UTF8.self) == "himidbye")
    #expect(String(decoding: replayOut, as: UTF8.self) == "himidbye")

    // Strips raw C1 OSC (0x9D ... 0x9C) outside UTF-8 sequences, C1-after-ESC
    // bypass ([0x1B, 0x9D, ...]), C1-inside-CSI, and DECID (ESC Z).
    let c1Attack: [UInt8] = [0x41, 0x9D, 0x35, 0x32, 0x3B, 0x9C, 0x42]
    #expect(
      String(decoding: liveSanitizer.sanitize(c1Attack), as: UTF8.self) == "AB"
    )
    let escC1Bypass: [UInt8] =
      [0x41, 0x1B, 0x9D] + Array("52;c;cHduZWQ=\u{07}".utf8) + [0x1B, 0x5A]
      + [0x1B, 0x5B, 0x31, 0x9D] + Array("52;c;?\u{07}".utf8) + [0x43]
    #expect(
      String(decoding: liveSanitizer.sanitize(escC1Bypass), as: UTF8.self)
        == "AC"
    )
  }

  @Test func consoleEscapeDetectorHandlesTildeDotAndCtrlBracket() {
    // Immediate ~. right after connecting detaches without leaking bytes.
    var d1 = ConsoleEscapeDetector()
    let r1 = d1.process(Array("~.".utf8))
    #expect(r1.detached)
    #expect(r1.forward.isEmpty)

    // Mid-line tilde forwards untouched; Enter then split `~` + `.` detaches.
    var d2 = ConsoleEscapeDetector()
    let p1 = d2.process(Array("ls ~/foo\r".utf8))
    #expect(!p1.detached)
    #expect(String(decoding: p1.forward, as: UTF8.self) == "ls ~/foo\r")
    let p2 = d2.process(Array("~".utf8))
    #expect(!p2.detached)
    #expect(p2.forward.isEmpty)
    let p3 = d2.process(Array(".".utf8))
    #expect(p3.detached)
    #expect(p3.forward.isEmpty)

    // `~~` sends one literal `~`; `~/` sends `~/`.
    var d3 = ConsoleEscapeDetector()
    let s1 = d3.process(Array("~~\r~/".utf8))
    #expect(!s1.detached)
    #expect(String(decoding: s1.forward, as: UTF8.self) == "~\r~/")

    // Ctrl-] detaches anywhere, preserving preceding bytes.
    var d4 = ConsoleEscapeDetector()
    let c1 = d4.process([UInt8(ascii: "a"), 0x1D, UInt8(ascii: "b")])
    #expect(c1.detached)
    #expect(c1.forward == [UInt8(ascii: "a")])

    // Trailing `~` at EOF flushes cleanly instead of dropping.
    var d5 = ConsoleEscapeDetector()
    let t1 = d5.process(Array("~".utf8))
    #expect(!t1.detached && t1.forward.isEmpty)
    #expect(d5.flush() == [0x7E])
    #expect(d5.flush().isEmpty)
  }

  @Test func cliParserSetAndAlignedTableFormatting() throws {
    let parsed = try CLIParser.parse([
      "set", "Ubuntu", "--name", "Linux", "--emoji", "🦊",
      "--cpus", "4", "--memory", "6", "--disk", "60",
      "--eject-iso", "--clipboard", "--offline", "--no-audio", "--mic",
    ])
    #expect(
      parsed
        == CLIInvocation(
          command: .set(
            identifier: "Ubuntu",
            params: UpdateVMParams(
              name: "Linux",
              emoji: "🦊",
              cpuCount: 4,
              memoryGiB: 6,
              diskSizeGiB: 60,
              ejectISO: true,
              clipboardSharing: true,
              networkMode: NetworkMode.none,
              audioOutputEnabled: false,
              microphoneEnabled: true
            )
          ),
          json: false
        )
    )

    // Rejects missing options or conflicting toggles.
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse(["set", "Ubuntu"])
    }
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse([
        "set", "Ubuntu", "--iso", "/a.iso", "--eject-iso",
      ])
    }
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse([
        "set", "Ubuntu", "--clipboard", "--no-clipboard",
      ])
    }
    #expect(throws: CLIUsageError.self) {
      _ = try CLIParser.parse(["set", "Ubuntu", "--offline", "--online"])
    }

    // 4-column space-aligned table with zero tabs and aligned emoji rows.
    let id1 = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    let id2 = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
    let vms = [
      VMInfo(
        config: VMConfig(
          id: id1, name: "Ubuntu", emoji: "🐧", cpuCount: 4, memoryGiB: 4),
        state: .running,
        ipAddress: "192.168.64.5"
      ),
      VMInfo(
        config: VMConfig(
          id: id2, name: "Server", emoji: "🖥️", cpuCount: 2, memoryGiB: 2),
        state: .running
      ),
    ]
    let table = CLIParser.formatTable(vms)
    #expect(!table.contains("\t"))
    let lines = table.split(separator: "\n").map(String.init)
    #expect(lines.count == 3)
    #expect(lines[0].hasPrefix("NAME"))
    #expect(lines[0].contains("IP ADDRESS"))
    // Verify visual column start of ID is identical on every row.
    let tokens = ["ID", id1.uuidString, id2.uuidString]
    let idOffsets = zip(lines, tokens).map { line, tok -> Int in
      let range = line.range(of: tok)!
      return CLIParser.displayWidth(String(line[..<range.lowerBound]))
    }
    #expect(idOffsets[0] == idOffsets[1])
    #expect(idOffsets[1] == idOffsets[2])
  }

  @Test func ipcLongSocketPathReturnsNilWithoutLeakingFD() throws {
    let deep = String(repeating: "/longdir", count: 18) + "/vetro.sock"
    #expect(deep.utf8.count > IPCSocketIO.maxUnixPathBytes)
    let client = IPCClient(socketURL: URL(fileURLWithPath: deep))

    func probeOpenFDCount() -> Int {
      (0..<Int32(512)).reduce(0) { count, fd in
        fcntl(fd, F_GETFD) >= 0 ? count + 1 : count
      }
    }

    let before = probeOpenFDCount()
    for _ in 0..<200 {
      let resp = try client.sendIfRunning(IPCRequest(command: .list))
      #expect(resp == nil)
    }
    let after = probeOpenFDCount()
    // 200 iterations would leak +200 FDs if connectIfListening leaked a socket;
    // allow slack for unrelated tests executing in parallel.
    #expect(after - before < 100)
  }

  @Test func resolveCompanionAppBundleAndOpenArguments() {
    let fakeHome = URL(fileURLWithPath: "/Users/example", isDirectory: true)

    let helperExec = "/Custom/Vetro.app/Contents/Helpers/vetro"
    let resolvedEnclosing = VetroCLI.resolveAppBundleURL(
      executablePath: helperExec,
      homeDirectory: fakeHome,
      appExists: { $0.path == "/Custom/Vetro.app" }
    )
    #expect(resolvedEnclosing?.path == "/Custom/Vetro.app")

    let siblingExec = "/tmp/dev/build/vetro"
    let resolvedSibling = VetroCLI.resolveAppBundleURL(
      executablePath: siblingExec,
      homeDirectory: fakeHome,
      appExists: { $0.path == "/tmp/dev/build/Vetro.app" }
    )
    #expect(resolvedSibling?.path == "/tmp/dev/build/Vetro.app")

    // ~/Applications/Vetro.app takes precedence over /Applications/Vetro.app.
    let fallbackExec = "/tmp/dev/.build/debug/vetro"
    let resolvedUserApps = VetroCLI.resolveAppBundleURL(
      executablePath: fallbackExec,
      homeDirectory: fakeHome,
      appExists: {
        $0.path == "/Users/example/Applications/Vetro.app"
          || $0.path == "/Applications/Vetro.app"
      }
    )
    #expect(resolvedUserApps?.path == "/Users/example/Applications/Vetro.app")

    let resolvedSystemApps = VetroCLI.resolveAppBundleURL(
      executablePath: fallbackExec,
      homeDirectory: fakeHome,
      appExists: { $0.path == "/Applications/Vetro.app" }
    )
    #expect(resolvedSystemApps?.path == "/Applications/Vetro.app")

    let missing = VetroCLI.resolveAppBundleURL(
      executablePath: fallbackExec,
      homeDirectory: fakeHome,
      appExists: { _ in false }
    )
    #expect(missing == nil)

    let appURL = URL(fileURLWithPath: "/Applications/Vetro.app")
    let relDataDir = URL(fileURLWithPath: "/tmp/work/../vetro-data")
    #expect(
      VetroCLI.openAppArguments(appURL: appURL, dataDirectory: relDataDir)
        == [
          "-n", "--env", "VETRO_DATA_DIR=/tmp/vetro-data", "-a",
          "/Applications/Vetro.app",
        ]
    )
  }

  @Test func startVMValidatesBeforeLaunchingApp() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = VMStore(baseDirectory: dir)
    let client = IPCClient(socketURL: store.socketURL)
    let created = try store.create(VMConfig.makeDefault(name: "Ubuntu"))

    // Unknown VM name fails immediately without launching Vetro.app.
    var launched = false
    #expect(throws: VetroError.self) {
      try VetroCLI.startVM(
        identifier: "does-not-exist",
        store: store,
        client: client,
        json: false,
        resolveApp: { URL(fileURLWithPath: "/Applications/Vetro.app") },
        launchApp: { _, _ in launched = true }
      )
    }
    #expect(!launched)

    // Externally locked VM also fails before launching Vetro.app.
    let lock = try store.acquireLock(for: created.id)
    defer { lock.release() }
    #expect(throws: VetroError.self) {
      try VetroCLI.startVM(
        identifier: "Ubuntu",
        store: store,
        client: client,
        json: false,
        resolveApp: { URL(fileURLWithPath: "/Applications/Vetro.app") },
        launchApp: { _, _ in launched = true }
      )
    }
    #expect(!launched)
  }

  @Test
  @MainActor
  func ipcDualInstanceRejectedByAppLock() throws {
    let dir = try makeShortTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = VMStore(baseDirectory: dir)
    let manager = VMManager(store: store)
    let first = IPCServer(manager: manager)
    let second = IPCServer(manager: manager)
    try first.start()
    defer { first.stop() }

    // Second IPCServer on the same directory fails immediately via app.lock.
    do {
      try second.start()
      Issue.record("Expected second IPCServer to fail with alreadyRunning")
    } catch VetroError.alreadyRunning(let msg) {
      #expect(msg.contains("another Vetro instance"))
    }

    // After first stops, second acquires app.lock and binds cleanly.
    first.stop()
    try second.start()
    second.stop()
  }
}
