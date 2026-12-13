import Darwin
import Foundation
import VetroCore

@main
struct VetroCLI {
  private static let jsonEncoder = VMStore.makeEncoder(pretty: true)
  private static let appNotRunning =
    "Vetro.app is not running (no active GUI machine session found)."

  @MainActor
  static func main() async {
    signal(SIGPIPE, SIG_IGN)
    let rawArgs = Array(CommandLine.arguments.dropFirst())
    let wantsJSON = rawArgs.contains("--json")

    let invocation: CLIInvocation
    do {
      invocation = try CLIParser.parse(rawArgs)
    } catch {
      emitError(error.localizedDescription, json: wantsJSON)
      Darwin.exit(2)
    }

    let store = VMStore()
    let client = IPCClient(socketURL: store.socketURL)
    do {
      try await execute(invocation, store: store, client: client)
      Darwin.exit(0)
    } catch {
      emitError(error.localizedDescription, json: invocation.json)
      Darwin.exit(1)
    }
  }

  // MARK: - Command Dispatch

  @MainActor
  private static func execute(
    _ invocation: CLIInvocation,
    store: VMStore,
    client: IPCClient
  ) async throws {
    let json = invocation.json

    switch invocation.command {
    case .help:
      emit(IPCResponse(ok: true, message: CLIParser.usageText), json: json)
    case .shellHelp:
      emit(IPCResponse(ok: true, message: CLIParser.shellUsageText), json: json)
    case .version:
      emit(
        IPCResponse(ok: true, message: VetroVersion.current),
        text: "vetro \(VetroVersion.current)",
        json: json
      )

    case .list:
      let vms: [VMInfo] =
        client.isServerRunning()
        ? (try sendChecked(IPCRequest(command: .list), via: client).vms ?? [])
        : try store.loadAll().map { VMInfo(config: $0, state: .stopped) }
      if json {
        emitJSON(IPCResponse(ok: true, vms: vms))
      } else {
        printTable(vms)
      }

    case .info(let id):
      let vm: VMInfo =
        client.isServerRunning()
        ? try sendVM(IPCRequest(command: .info, identifier: id), via: client)
        : VMInfo(
          config: try VMStore.resolveConfig(
            identifier: id,
            in: try store.loadAll()
          ),
          state: .stopped
        )
      if json { emitJSON(IPCResponse(ok: true, vm: vm)) } else { printInfo(vm) }

    case .create(var params):
      params.isoPath =
        URL(
          fileURLWithPath: (params.isoPath as NSString).expandingTildeInPath
        ).standardizedFileURL.path
      let vm: VMInfo =
        client.isServerRunning()
        ? try sendVM(IPCRequest(command: .create, create: params), via: client)
        : VMInfo(
          config: try store.create(try params.makeConfig()),
          state: .stopped
        )
      emit(
        IPCResponse(ok: true, message: "Created \(vm.name)", vm: vm),
        text: "Created \(vm.emoji) \(vm.name) (\(vm.id.uuidString))",
        json: json
      )

    case .start(let id):
      try control(
        .start,
        id: id,
        verb: "Started",
        hint: "Vetro.app is not running. Open Vetro.app to start machines in "
          + "the GUI, or run 'vetro run \(id)' for standalone headless execution.",
        via: client,
        json: json
      )
    case .pause(let id):
      try control(.pause, id: id, verb: "Paused", via: client, json: json)
    case .resume(let id):
      try control(.resume, id: id, verb: "Resumed", via: client, json: json)
    case .stop(let id, let force):
      try control(
        force ? .forceStop : .stop,
        id: id,
        verb: "Stopped",
        via: client,
        json: json
      )

    case .delete(let id, let confirmed):
      if !confirmed, !(try confirmDelete(id, json: json)) { return }
      if client.isServerRunning() {
        let resp = try sendChecked(
          IPCRequest(command: .delete, identifier: id),
          via: client
        )
        emit(resp, text: resp.message ?? "Deleted \(id)", json: json)
      } else {
        let cfg = try VMStore.resolveConfig(
          identifier: id,
          in: try store.loadAll()
        )
        try store.delete(id: cfg.id)
        emit(
          IPCResponse(
            ok: true,
            message: "Deleted \(cfg.name)",
            vm: VMInfo(config: cfg, state: .stopped)
          ),
          text: "Deleted \(cfg.emoji) \(cfg.name)",
          json: json
        )
      }

    case .run(let id, let headless):
      try await runStandalone(
        identifier: id,
        headless: headless,
        store: store,
        client: client,
        json: json
      )
    case .shell(let id):
      try runShell(identifier: id, client: client)
    }
  }

  // MARK: - Interactive Serial Shell

  private nonisolated(unsafe) static var savedTermios: termios?

  private static func restoreTerminal() {
    if var original = savedTermios {
      _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
      savedTermios = nil
    }
  }

  private static func enterRawTerminal() {
    guard isatty(STDIN_FILENO) != 0 else { return }
    var original = termios()
    guard tcgetattr(STDIN_FILENO, &original) == 0 else { return }
    savedTermios = original
    atexit { VetroCLI.restoreTerminal() }
    var raw = original
    cfmakeraw(&raw)
    _ = tcsetattr(STDIN_FILENO, TCSANOW, &raw)
  }

  /// Bridges stdin/stdout to a serial console FD with `TerminalOutputSanitizer`
  /// until EOF or `Ctrl-]` (`0x1D`). Returns `true` if the user pressed `Ctrl-]`.
  private static func bridgeSanitizedStream(
    fd sockFD: Int32,
    initialOutput: Data
  ) -> Bool {
    var sanitizer = TerminalOutputSanitizer()
    if !initialOutput.isEmpty {
      let safe = sanitizer.sanitize([UInt8](initialOutput))
      if !safe.isEmpty { _ = POSIXIO.writeAll(fd: STDOUT_FILENO, safe) }
    }

    var buf = [UInt8](repeating: 0, count: 4_096)
    let mask = Int16(POLLIN | POLLHUP | POLLERR)

    while true {
      var pfds = [
        pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
        pollfd(fd: sockFD, events: Int16(POLLIN), revents: 0),
      ]
      let ready = Darwin.poll(&pfds, nfds_t(pfds.count), -1)
      if ready < 0 {
        if errno == EINTR { continue }
        return false
      }

      if (pfds[1].revents & mask) != 0 {
        let n = POSIXIO.read(fd: sockFD, into: &buf)
        if n <= 0 { return false }
        let safe = sanitizer.sanitize(Array(buf[0..<n]))
        if !safe.isEmpty && POSIXIO.writeAll(fd: STDOUT_FILENO, safe) != 0 {
          return false
        }
      }

      if (pfds[0].revents & mask) != 0 {
        let n = POSIXIO.read(fd: STDIN_FILENO, into: &buf)
        if n <= 0 { return false }
        if let idx = buf[0..<n].firstIndex(of: 0x1D) {  // Ctrl-]
          if idx > 0 { _ = POSIXIO.writeAll(fd: sockFD, buf[0..<idx]) }
          return true
        }
        if POSIXIO.writeAll(fd: sockFD, buf[0..<n]) != 0 { return false }
      }
    }
  }

  private static func runShell(identifier: String, client: IPCClient) throws {
    guard client.isServerRunning() else {
      throw VetroError.operation(
        "Vetro.app is not running. Start '\(identifier)' in Vetro.app first."
      )
    }
    let (sockFD, vm, initialOutput) = try client.openConsole(
      identifier: identifier
    )
    defer { Darwin.close(sockFD) }

    print("Connected to \(vm.emoji) \(vm.name) (Ctrl-] to detach).")
    fflush(stdout)

    enterRawTerminal()
    defer { restoreTerminal() }
    signal(SIGTERM) { _ in
      VetroCLI.restoreTerminal()
      Darwin._exit(143)
    }
    signal(SIGHUP) { _ in
      VetroCLI.restoreTerminal()
      Darwin._exit(129)
    }

    let detached = bridgeSanitizedStream(
      fd: sockFD,
      initialOutput: initialOutput
    )
    restoreTerminal()
    print(detached ? "\nDetached." : "\nConnection closed.")
  }

  // MARK: - Standalone Headless Runner

  @MainActor
  private static var activeConsoleFD: Int32 = -1

  @MainActor
  private static func runStandalone(
    identifier: String,
    headless: Bool,
    store: VMStore,
    client: IPCClient,
    json: Bool
  ) async throws {
    if client.isServerRunning(),
      let resp = try? client.send(
        IPCRequest(command: .info, identifier: identifier)
      ),
      resp.ok, let vm = resp.vm,
      vm.state != VMState.stopped.rawValue, vm.state != VMState.error.rawValue
    {
      throw VetroError.operation(
        "'\(vm.name)' is already \(vm.state) in Vetro.app; stop it there first"
      )
    }

    let config = try VMStore.resolveConfig(
      identifier: identifier,
      in: try store.loadAll()
    )
    let runtime = VMRuntime(config: config, store: store)
    try await runtime.start(headless: headless)

    let interactiveTTY =
      !json && isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0

    var stopRequested = false
    let requestShutdown: @MainActor () -> Void = {
      restoreTerminal()
      if activeConsoleFD >= 0 {
        _ = Darwin.shutdown(activeConsoleFD, SHUT_RDWR)
      }
      if !stopRequested {
        stopRequested = true
        if !json {
          fputs(
            "\nShutting down gracefully (Ctrl-C again to force)...\n",
            stderr
          )
        }
        try? runtime.requestStop()
        Task { @MainActor in
          try? await Task.sleep(for: .seconds(15))
          if runtime.state.isActive { try? await runtime.forceStop() }
        }
      } else {
        if !json { fputs("\nForcing power off...\n", stderr) }
        Task { @MainActor in try? await runtime.forceStop() }
      }
    }

    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM] {
      signal(sig, SIG_IGN)
      let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
      src.setEventHandler { MainActor.assumeIsolated { requestShutdown() } }
      src.resume()
      sources.append(src)
    }
    defer { for src in sources { src.cancel() } }

    if interactiveTTY, let console = runtime.serialConsole {
      try console.reserveClient()
      var pair: [Int32] = [-1, -1]
      guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
        let err = POSIXIO.errorString()
        console.releaseReservation()
        try? await runtime.forceStop()
        throw VetroError.operation("socketpair failed: \(err)")
      }
      var one: Int32 = 1
      for fd in pair {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = setsockopt(
          fd,
          SOL_SOCKET,
          SO_NOSIGPIPE,
          &one,
          socklen_t(MemoryLayout<Int32>.size)
        )
      }
      let serverFD = pair[0]
      let clientFD = pair[1]
      activeConsoleFD = clientFD
      defer {
        activeConsoleFD = -1
        Darwin.close(clientFD)
      }

      print(
        "Running \(runtime.config.emoji) \(runtime.config.name) "
          + "(Ctrl-] to stop; installer boot may take ~30s)."
      )
      fflush(stdout)

      enterRawTerminal()
      defer { restoreTerminal() }
      signal(SIGHUP) { _ in
        VetroCLI.restoreTerminal()
        Darwin._exit(129)
      }

      DispatchQueue.global().async {
        console.bridgeReservedClient(fd: serverFD)
        Darwin.close(serverFD)
      }
      let stoppedByUser = await Task.detached {
        VetroCLI.bridgeSanitizedStream(fd: clientFD, initialOutput: Data())
      }.value
      restoreTerminal()
      if stoppedByUser && runtime.state.isActive {
        requestShutdown()
      }
    } else {
      emit(
        IPCResponse(
          ok: true,
          message: "Running \(runtime.config.name)",
          vm: runtime.makeInfo()
        ),
        text: "Running \(runtime.config.emoji) \(runtime.config.name) "
          + "(\(runtime.id.uuidString)). Press Ctrl-C to shut down.",
        json: json
      )
      fflush(stdout)
    }

    while runtime.state.isActive {
      try? await Task.sleep(for: .milliseconds(100))
    }
    if runtime.state == .error {
      throw VetroError.operation(
        runtime.lastError ?? "virtual machine stopped with an error"
      )
    }
    emit(
      IPCResponse(
        ok: true,
        message: "Stopped \(runtime.config.name)",
        vm: runtime.makeInfo()
      ),
      text: "Stopped \(runtime.config.emoji) \(runtime.config.name).",
      json: json
    )
  }

  // MARK: - Helpers

  private static func control(
    _ cmd: IPCCommand,
    id: String,
    verb: String,
    hint: String = appNotRunning,
    via client: IPCClient,
    json: Bool
  ) throws {
    guard client.isServerRunning() else { throw VetroError.operation(hint) }
    let resp = try sendChecked(
      IPCRequest(command: cmd, identifier: id),
      via: client
    )
    emit(resp, text: resp.message ?? "\(verb) \(id)", json: json)
  }

  private static func confirmDelete(_ id: String, json: Bool) throws -> Bool {
    guard !json, isatty(STDIN_FILENO) != 0 else {
      throw VetroError.validation(
        "Refusing to delete '\(id)' without confirmation. Pass --yes."
      )
    }
    fputs("Delete '\(id)' and its disk permanently? [y/N]: ", stderr)
    let ans =
      readLine(strippingNewline: true)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased() ?? ""
    if ans == "y" || ans == "yes" { return true }
    print("Cancelled.")
    return false
  }

  private static func sendVM(
    _ request: IPCRequest,
    via client: IPCClient
  ) throws -> VMInfo {
    guard let vm = try sendChecked(request, via: client).vm else {
      throw VetroError.ipcError("server returned empty machine info")
    }
    return vm
  }

  private static func sendChecked(
    _ request: IPCRequest,
    via client: IPCClient
  ) throws -> IPCResponse {
    let response = try client.send(request)
    guard response.ok else {
      throw VetroError.operation(response.error ?? "request failed")
    }
    return response
  }

  private static func emit(
    _ response: IPCResponse,
    text: String? = nil,
    json: Bool
  ) {
    if json {
      emitJSON(response)
    } else {
      print(text ?? response.message ?? "")
    }
  }

  private static func emitError(_ message: String, json: Bool) {
    if json {
      emitJSON(IPCResponse.failure(message))
    } else {
      fputs("Error: \(message)\n", stderr)
    }
  }

  private static func emitJSON<T: Encodable>(_ value: T) {
    if let data = try? jsonEncoder.encode(value),
      let text = String(data: data, encoding: .utf8)
    {
      print(text)
    }
  }

  private static func printTable(_ vms: [VMInfo]) {
    guard !vms.isEmpty else {
      print("No machines.")
      return
    }
    for vm in vms {
      let net = vm.networkMode == .none ? "offline" : "nat"
      let clip = vm.clipboardSharing ? "clipboard:on" : "clipboard:off"
      print(
        "\(vm.emoji) \(vm.name)\t\(vm.state)\t"
          + "\(vm.cpuCount)c/\(vm.memoryGiB)GB/\(vm.diskSizeGiB)GB\t"
          + "\(net)\t\(vm.ipAddress ?? "-")\t\(clip)\t\(vm.id.uuidString)"
      )
    }
  }

  private static func printInfo(_ vm: VMInfo) {
    let ipLine = vm.ipAddress.map { "\nIP Address: \($0)" } ?? ""
    print(
      """
      Name:       \(vm.emoji) \(vm.name)
      ID:         \(vm.id.uuidString)
      State:      \(vm.state)\(ipLine)
      CPU:        \(vm.cpuCount) cores
      Memory:     \(vm.memoryGiB) GB
      Disk:       \(vm.diskSizeGiB) GB
      Network:    \(vm.networkMode.displayName)
      Clipboard:  \(vm.clipboardSharing ? "On" : "Off")
      Audio out:  \(vm.audioOutputEnabled ? "On" : "Off")
      Microphone: \(vm.microphoneEnabled ? "On" : "Off")
      Folders:    \(vm.sharedFolderCount)
      ISO:        \(vm.isoPath ?? "None")
      """
    )
  }
}
