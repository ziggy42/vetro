import Darwin
import Foundation
import MachO
import Synchronization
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
      let vms: [VMInfo]
      if let resp = try sendIfRunningChecked(
        IPCRequest(command: .list),
        via: client
      ) {
        vms = resp.vms ?? []
      } else {
        let (configs, warnings) = try store.loadAllWithDiagnostics()
        for warning in warnings {
          fputs("Warning: \(warning)\n", stderr)
        }
        vms = configs.map { cfg in
          let locked = store.isLocked(id: cfg.id)
          return VMInfo(
            config: cfg,
            state: locked ? .running : .stopped,
            runningExternally: locked
          )
        }
      }
      if json {
        emitJSON(IPCResponse(ok: true, vms: vms))
      } else {
        printTable(vms)
      }

    case .info(let id):
      let vm: VMInfo
      if let resp = try client.sendIfRunning(
        IPCRequest(command: .info, identifier: id)
      ), resp.ok {
        vm = try unwrapVM(resp)
      } else {
        let cfg = try VMStore.resolveConfig(
          identifier: id,
          in: try store.loadAll()
        )
        let locked = store.isLocked(id: cfg.id)
        vm = VMInfo(
          config: cfg,
          state: locked ? .running : .stopped,
          runningExternally: locked
        )
      }
      if json { emitJSON(IPCResponse(ok: true, vm: vm)) } else { printInfo(vm) }

    case .create(var params):
      params.isoPath =
        URL(
          fileURLWithPath: (params.isoPath as NSString).expandingTildeInPath
        ).standardizedFileURL.path
      let vm = VMInfo(
        config: try store.create(try params.makeConfig()),
        state: .stopped
      )
      notifyAppRefresh(via: client)
      emit(
        IPCResponse(ok: true, message: "Created \(vm.name)", vm: vm),
        text: "Created \(vm.emoji) \(vm.name) (\(vm.id.uuidString))",
        json: json
      )

    case .set(let id, var params):
      if let rawISO = params.isoPath {
        params.isoPath =
          URL(
            fileURLWithPath: (rawISO as NSString).expandingTildeInPath
          ).standardizedFileURL.path
      }
      let vm: VMInfo
      if params.isEjectISOOnly,
        let infoResp = try sendIfRunningChecked(
          IPCRequest(command: .info, identifier: id),
          via: client
        ),
        let running = infoResp.vm,
        !running.runningExternally,
        running.state == VMState.running.rawValue
          || running.state == VMState.paused.rawValue
      {
        guard
          let ejectResp = try sendIfRunningChecked(
            IPCRequest(command: .ejectISO, identifier: id),
            via: client
          )
        else { throw VetroError.operation(appNotRunning) }
        vm = try unwrapVM(ejectResp)
      } else {
        let cfg = try VMStore.resolveConfig(
          identifier: id,
          in: try store.loadAll()
        )
        let runtime = VMRuntime(config: cfg, store: store)
        try runtime.updateConfig(try params.apply(to: cfg))
        notifyAppRefresh(via: client)
        runtime.refreshExternalLockState()
        vm = runtime.makeInfo()
      }
      emit(
        IPCResponse(ok: true, message: "Updated \(vm.name)", vm: vm),
        text: "Updated \(vm.emoji) \(vm.name) (\(vm.id.uuidString))",
        json: json
      )

    case .start(let id):
      try startVM(
        identifier: id,
        store: store,
        client: client,
        json: json
      )
    case .pause(let id):
      try control(.pause, id: id, verb: "Paused", via: client, json: json)
    case .resume(let id):
      try control(.resume, id: id, verb: "Resumed", via: client, json: json)
    case .stop(let id, let force):
      try stopVM(
        identifier: id,
        force: force,
        store: store,
        client: client,
        json: json
      )

    case .delete(let id, let confirmed):
      if !confirmed, !(try confirmDelete(id, json: json)) { return }
      let cfg = try VMStore.resolveConfig(
        identifier: id,
        in: try store.loadAll()
      )
      try store.delete(id: cfg.id)
      notifyAppRefresh(via: client)
      emit(
        IPCResponse(
          ok: true,
          message: "Deleted \(cfg.name)",
          vm: VMInfo(config: cfg, state: .stopped)
        ),
        text: "Deleted \(cfg.emoji) \(cfg.name)",
        json: json
      )

    case .run(let id):
      try await runStandalone(
        identifier: id,
        store: store,
        client: client,
        json: json
      )
    case .shell(let id):
      try runShell(identifier: id, client: client)
    }
  }

  // MARK: - Interactive Serial Shell

  private struct TerminalState: ~Copyable {
    var saved = termios()
    var active = false
  }

  private static let termState = Mutex(TerminalState())
  private static let signalQueue = DispatchQueue(
    label: "io.github.ziggy42.vetro.cli.signals"
  )

  private static let terminalResetSequence: [UInt8] = Array(
    "\u{1B}[?1049l\u{1B}[?1000;1002;1003;1006l\u{1B}[?2004l\u{1B}[?25h\u{1B}[0m"
      .utf8
  )

  private static func restoreTerminal() {
    let original: termios? = termState.withLock { s in
      guard s.active else { return nil }
      s.active = false
      return s.saved
    }
    guard var original else { return }
    _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
    if isatty(STDOUT_FILENO) != 0 {
      _ = POSIXIO.writeAll(fd: STDOUT_FILENO, terminalResetSequence)
    }
  }

  private static func enterRawTerminal() {
    guard isatty(STDIN_FILENO) != 0 else { return }
    var original = termios()
    guard tcgetattr(STDIN_FILENO, &original) == 0 else { return }
    termState.withLock { s in
      s.saved = original
      s.active = true
    }
    atexit { VetroCLI.restoreTerminal() }
    var raw = original
    cfmakeraw(&raw)
    _ = tcsetattr(STDIN_FILENO, TCSANOW, &raw)
  }

  private static func installTermRestoreSignals(
    _ signals: [Int32]
  ) -> [DispatchSourceSignal] {
    signals.map { sig in
      signal(sig, SIG_IGN)
      let src = DispatchSource.makeSignalSource(
        signal: sig,
        queue: signalQueue
      )
      src.setEventHandler {
        VetroCLI.restoreTerminal()
        Darwin._exit(128 + sig)
      }
      src.resume()
      return src
    }
  }

  /// Bridges stdin/stdout to a serial console FD with `TerminalOutputSanitizer`
  /// until EOF, `~.`, or `Ctrl-]` (`0x1D`). Returns `true` if detached by user.
  private static func bridgeSanitizedStream(
    fd sockFD: Int32,
    initialOutput: Data
  ) -> Bool {
    var sanitizer = TerminalOutputSanitizer(stripDeviceQueries: false)
    var escapeDetector = ConsoleEscapeDetector()
    if !initialOutput.isEmpty {
      var replaySanitizer = TerminalOutputSanitizer(stripDeviceQueries: true)
      let safe = replaySanitizer.sanitize([UInt8](initialOutput))
      if !safe.isEmpty { _ = POSIXIO.writeAll(fd: STDOUT_FILENO, safe) }
    }

    var buf = [UInt8](repeating: 0, count: 4_096)
    let mask = Int16(POLLIN | POLLHUP | POLLERR)
    var stdinClosed = false

    while true {
      var pfds: [pollfd] = [
        pollfd(fd: sockFD, events: Int16(POLLIN), revents: 0)
      ]
      if !stdinClosed {
        pfds.append(
          pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        )
      }
      // After piped stdin hits EOF, drain guest output until 300ms idle.
      let timeout: Int32 = stdinClosed ? 300 : -1
      let ready = Darwin.poll(&pfds, nfds_t(pfds.count), timeout)
      if ready < 0 {
        if errno == EINTR { continue }
        return false
      }
      if ready == 0 { return false }

      if (pfds[0].revents & mask) != 0 {
        let n = POSIXIO.read(fd: sockFD, into: &buf)
        if n <= 0 { return false }
        let safe = sanitizer.sanitize(Array(buf[0..<n]))
        if !safe.isEmpty && POSIXIO.writeAll(fd: STDOUT_FILENO, safe) != 0 {
          return false
        }
      }

      if !stdinClosed, (pfds[1].revents & mask) != 0 {
        let n = POSIXIO.read(fd: STDIN_FILENO, into: &buf)
        if n < 0 {
          if errno == EINTR { continue }
          stdinClosed = true
          continue
        }
        if n == 0 {
          let pending = escapeDetector.flush()
          if !pending.isEmpty { _ = POSIXIO.writeAll(fd: sockFD, pending) }
          stdinClosed = true
          continue
        }
        let (forward, detached) = escapeDetector.process(buf[0..<n])
        if !forward.isEmpty && POSIXIO.writeAll(fd: sockFD, forward) != 0 {
          return false
        }
        if detached { return true }
      }
    }
  }

  private static func runShell(identifier: String, client: IPCClient) throws {
    let (sockFD, vm, initialOutput) = try client.openConsole(
      identifier: identifier
    )
    defer { Darwin.close(sockFD) }

    print(
      "Connected to \(vm.emoji) \(vm.name) "
        + "(press Enter, then ~. to detach, or Ctrl-])."
    )
    fflush(stdout)

    enterRawTerminal()
    defer { restoreTerminal() }
    let sigSources = installTermRestoreSignals([SIGINT, SIGTERM, SIGHUP])
    defer { for src in sigSources { src.cancel() } }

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
    store: VMStore,
    client: IPCClient,
    json: Bool
  ) async throws {
    if let resp = try? client.sendIfRunning(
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

    var stopRequested = false
    var forceStopRequested = false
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
        forceStopRequested = true
        if !json { fputs("\nForcing power off...\n", stderr) }
        Task { @MainActor in try? await runtime.forceStop() }
      }
    }

    let requestForceStop: @MainActor () -> Void = {
      restoreTerminal()
      if activeConsoleFD >= 0 {
        _ = Darwin.shutdown(activeConsoleFD, SHUT_RDWR)
      }
      stopRequested = true
      forceStopRequested = true
      if !json { fputs("\nForcing power off...\n", stderr) }
      Task { @MainActor in try? await runtime.forceStop() }
    }

    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM, SIGHUP] {
      signal(sig, SIG_IGN)
      let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
      src.setEventHandler { MainActor.assumeIsolated { requestShutdown() } }
      src.resume()
      sources.append(src)
    }
    signal(SIGUSR1, SIG_IGN)
    let forceSrc = DispatchSource.makeSignalSource(
      signal: SIGUSR1,
      queue: .main
    )
    forceSrc.setEventHandler {
      MainActor.assumeIsolated { requestForceStop() }
    }
    forceSrc.resume()
    sources.append(forceSrc)
    defer { for src in sources { src.cancel() } }

    try await runtime.start(headless: true)
    Task.detached(priority: .utility) {
      notifyAppRefresh(via: client)
    }
    defer { notifyAppRefresh(via: client) }

    if forceStopRequested {
      if runtime.state.isActive { try? await runtime.forceStop() }
    } else if stopRequested {
      if runtime.state == .running { try? runtime.requestStop() }
    } else {
      let interactiveTTY =
        !json && isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0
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
        var sendTV = timeval(
          tv_sec: IPCConstants.consoleWriteTimeoutSeconds,
          tv_usec: 0
        )
        _ = setsockopt(
          serverFD,
          SOL_SOCKET,
          SO_SNDTIMEO,
          &sendTV,
          socklen_t(MemoryLayout<timeval>.size)
        )
        activeConsoleFD = clientFD
        defer {
          activeConsoleFD = -1
          Darwin.close(clientFD)
        }

        print(
          "Running \(runtime.config.emoji) \(runtime.config.name) "
            + "(press Enter, then ~. to stop, or Ctrl-])."
        )
        fflush(stdout)

        enterRawTerminal()
        defer { restoreTerminal() }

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
      } else if !json {
        print(
          "Running \(runtime.config.emoji) \(runtime.config.name) "
            + "(\(runtime.id.uuidString)). Press Ctrl-C to shut down."
        )
        fflush(stdout)
      }
    }

    await runtime.waitUntilInactive()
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

  private static func notifyAppRefresh(via client: IPCClient) {
    let fast = IPCClient(socketURL: client.socketURL, ioTimeoutSeconds: 1)
    _ = try? fast.sendIfRunning(IPCRequest(command: .refresh))
  }

  /// Resolves the companion `Vetro.app` bundle for the running `vetro` binary:
  /// 1. `<App>.app/Contents/Helpers/vetro` -> `<App>.app`
  /// 2. Sibling `<execDir>/Vetro.app` (e.g. `./build/vetro`)
  /// 3. `~/Applications/Vetro.app`
  /// 4. `/Applications/Vetro.app`
  static func resolveAppBundleURL(
    executablePath: String? = currentExecutablePath(),
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    appExists: (URL) -> Bool = defaultAppBundleExists
  ) -> URL? {
    if let execPath = executablePath, !execPath.isEmpty {
      let execURL = URL(fileURLWithPath: execPath).resolvingSymlinksInPath()
      let execDir = execURL.deletingLastPathComponent()
      if execDir.lastPathComponent == "Helpers" {
        let contentsDir = execDir.deletingLastPathComponent()
        if contentsDir.lastPathComponent == "Contents" {
          let enclosingApp = contentsDir.deletingLastPathComponent()
          if enclosingApp.pathExtension == "app", appExists(enclosingApp) {
            return enclosingApp
          }
        }
      }
      let siblingApp = execDir.appending(
        path: "Vetro.app",
        directoryHint: .isDirectory
      )
      if appExists(siblingApp) {
        return siblingApp
      }
    }
    let userApplicationsApp = homeDirectory.appending(
      path: "Applications/Vetro.app",
      directoryHint: .isDirectory
    )
    if appExists(userApplicationsApp) {
      return userApplicationsApp
    }
    let applicationsApp = URL(
      fileURLWithPath: "/Applications/Vetro.app",
      isDirectory: true
    )
    return appExists(applicationsApp) ? applicationsApp : nil
  }

  static func openAppArguments(appURL: URL, dataDirectory: URL) -> [String] {
    let absDataDir = dataDirectory.standardizedFileURL.path
    return ["-n", "--env", "VETRO_DATA_DIR=\(absDataDir)", "-a", appURL.path]
  }

  static func startVM(
    identifier: String,
    store: VMStore,
    client: IPCClient,
    json: Bool,
    resolveApp: () -> URL? = { resolveAppBundleURL() },
    launchApp: (URL, URL) throws -> Void = launchCompanionApp,
    waitTimeout: Duration = .seconds(15)
  ) throws {
    if let resp = try sendIfRunningChecked(
      IPCRequest(command: .start, identifier: identifier),
      via: client
    ) {
      emit(resp, text: resp.message ?? "Started \(identifier)", json: json)
      return
    }

    // Validate the target VM before launching Vetro.app so typos, ambiguous
    // names, or externally locked VMs fail immediately.
    let cfg = try VMStore.resolveConfig(
      identifier: identifier,
      in: try store.loadAll()
    )
    if store.isLocked(id: cfg.id) {
      throw VetroError.operation(
        "'\(cfg.name)' is already running in another process"
      )
    }

    guard let appURL = resolveApp() else {
      throw VetroError.operation(
        "Vetro.app not found. Open Vetro.app first, or run "
          + "'vetro run \(cfg.name)' for standalone headless execution."
      )
    }
    try launchApp(appURL, store.baseDirectory)

    let deadline = ContinuousClock.now + waitTimeout
    while !client.isServerListening() {
      guard ContinuousClock.now < deadline else {
        throw VetroError.operation(
          "Vetro.app is still opening; once it finishes launching, retry "
            + "'vetro start' (or use 'vetro run' to boot in this terminal)."
        )
      }
      usleep(100_000)
    }
    try control(
      .start,
      id: cfg.id.uuidString,
      verb: "Started",
      hint: "Vetro.app is not responding. Retry 'vetro start \(cfg.name)' "
        + "or run 'vetro run \(cfg.name)' for standalone headless execution.",
      via: client,
      json: json
    )
  }

  private static func launchCompanionApp(
    at appURL: URL,
    dataDirectory: URL
  ) throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    proc.arguments = openAppArguments(
      appURL: appURL,
      dataDirectory: dataDirectory
    )
    do {
      try proc.run()
    } catch {
      throw VetroError.operation(
        "failed to launch Vetro.app: \(error.localizedDescription)"
      )
    }
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
      throw VetroError.operation(
        "failed to launch Vetro.app at \(appURL.path)"
      )
    }
  }

  private static func currentExecutablePath() -> String? {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    guard size > 0 else { return CommandLine.arguments.first }
    var buf = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buf, &size) == 0 else {
      return CommandLine.arguments.first
    }
    let raw = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    if let resolved = realpath(raw, nil) {
      defer { free(resolved) }
      return String(cString: resolved)
    }
    return raw
  }

  private static func defaultAppBundleExists(_ url: URL) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(
      atPath: url.path,
      isDirectory: &isDir
    ) && isDir.boolValue
  }

  private static func stopVM(
    identifier: String,
    force: Bool,
    store: VMStore,
    client: IPCClient,
    json: Bool
  ) throws {
    if let infoResp = try sendIfRunningChecked(
      IPCRequest(command: .info, identifier: identifier),
      via: client
    ),
      let vm = infoResp.vm,
      !vm.runningExternally,
      vm.state != VMState.stopped.rawValue,
      vm.state != VMState.error.rawValue
    {
      try control(
        force ? .forceStop : .stop,
        id: identifier,
        verb: "Stopped",
        via: client,
        json: json
      )
      return
    }

    let cfg = try VMStore.resolveConfig(
      identifier: identifier,
      in: try store.loadAll()
    )
    guard let pid = store.holderPID(id: cfg.id) else {
      throw VetroError.operation("'\(cfg.name)' is not running")
    }
    guard pid > 1, pid != getpid(), isVetroCLIProcess(pid: pid) else {
      throw VetroError.operation(
        "'\(cfg.name)' is locked by PID \(pid) (not a standalone vetro process)"
      )
    }
    if force {
      if kill(pid, SIGUSR1) != 0 && errno != ESRCH {
        throw VetroError.operation(
          "failed to signal PID \(pid): \(POSIXIO.errorString())"
        )
      }
      let deadline = ContinuousClock.now + .milliseconds(1_500)
      while ContinuousClock.now < deadline,
        store.holderPID(id: cfg.id) == pid
      {
        usleep(50_000)
      }
      if store.holderPID(id: cfg.id) == pid {
        _ = kill(pid, SIGKILL)
        let killDeadline = ContinuousClock.now + .milliseconds(500)
        while ContinuousClock.now < killDeadline,
          store.holderPID(id: cfg.id) == pid
        {
          usleep(25_000)
        }
      }
      if store.holderPID(id: cfg.id) == pid {
        throw VetroError.operation(
          "failed to stop '\(cfg.name)' (PID \(pid) still holds lock)"
        )
      }
      notifyAppRefresh(via: client)
      let msg = "Stopped \(cfg.name)"
      emit(
        IPCResponse(
          ok: true,
          message: msg,
          vm: VMInfo(config: cfg, state: .stopped)
        ),
        text: msg,
        json: json
      )
    } else {
      if kill(pid, SIGTERM) != 0 && errno != ESRCH {
        throw VetroError.operation(
          "failed to signal PID \(pid): \(POSIXIO.errorString())"
        )
      }
      let msg = "Sent shutdown signal to \(cfg.name)"
      emit(
        IPCResponse(
          ok: true,
          message: msg,
          vm: VMInfo(config: cfg, state: .running, runningExternally: true)
        ),
        text: msg,
        json: json
      )
    }
  }

  private static func isVetroCLIProcess(pid: pid_t) -> Bool {
    var buf = [CChar](repeating: 0, count: 4_096)
    let len = proc_pidpath(pid, &buf, UInt32(buf.count))
    guard len > 0 else { return false }
    let path = buf.withUnsafeBufferPointer {
      String(cString: $0.baseAddress!)
    }
    return URL(fileURLWithPath: path).lastPathComponent == "vetro"
  }

  private static func control(
    _ cmd: IPCCommand,
    id: String,
    verb: String,
    hint: String = appNotRunning,
    via client: IPCClient,
    json: Bool
  ) throws {
    guard
      let resp = try sendIfRunningChecked(
        IPCRequest(command: cmd, identifier: id),
        via: client
      )
    else { throw VetroError.operation(hint) }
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

  private static func unwrapVM(_ response: IPCResponse) throws -> VMInfo {
    guard let vm = response.vm else {
      throw VetroError.ipcError("server returned empty machine info")
    }
    return vm
  }

  private static func sendIfRunningChecked(
    _ request: IPCRequest,
    via client: IPCClient
  ) throws -> IPCResponse? {
    guard let response = try client.sendIfRunning(request) else { return nil }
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
    print(CLIParser.formatTable(vms))
  }

  private static func printInfo(_ vm: VMInfo) {
    let stateLabel = vm.runningExternally ? "running (cli)" : vm.state
    let ipLine = vm.ipAddress.map { "\nIP Address: \($0)" } ?? ""
    let isoLine: String =
      if let iso = vm.isoPath {
        vm.isoMissing ? "\(iso) (missing)" : iso
      } else {
        "None"
      }
    print(
      """
      Name:       \(vm.emoji) \(vm.name)
      ID:         \(vm.id.uuidString)
      State:      \(stateLabel)\(ipLine)
      CPU:        \(vm.cpuCount) cores
      Memory:     \(vm.memoryGiB) GB
      Disk:       \(vm.diskSizeGiB) GB
      Network:    \(vm.networkMode.displayName)
      Clipboard:  \(vm.clipboardSharing ? "On" : "Off")
      Audio out:  \(vm.audioOutputEnabled ? "On" : "Off")
      Microphone: \(vm.microphoneEnabled ? "On" : "Off")
      Folders:    \(vm.sharedFolderCount)
      ISO:        \(isoLine)
      """
    )
  }
}
