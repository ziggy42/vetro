import Darwin
import Foundation
import Synchronization
import VetroCore

@main
struct VetroCLI {
  private static let jsonEncoder = VMStore.makeEncoder(pretty: true)

  @MainActor
  static func main() {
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
      try execute(invocation, store: store, client: client)
      Darwin.exit(0)
    } catch {
      emitError(error.localizedDescription, json: invocation.json)
      Darwin.exit(1)
    }
  }

  // MARK: - Command Dispatch

  @MainActor
  static func execute(
    _ invocation: CLIInvocation,
    store: VMStore,
    client: IPCClient
  ) throws {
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
        vms = configs.map { VMInfo(offline: $0, store: store) }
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
        vm = VMInfo(
          offline: try VMStore.resolveConfig(
            identifier: id,
            in: try store.loadAll()
          ),
          store: store
        )
      }
      if json { emitJSON(IPCResponse(ok: true, vm: vm)) } else { printInfo(vm) }

    case .create(var params):
      params.isoPath = absolutePath(params.isoPath)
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

    case .clone(let id, let name):
      let source = try VMStore.resolveConfig(
        identifier: id,
        in: try store.loadAll()
      )
      let vm = VMInfo(
        config: try store.clone(id: source.id, name: name),
        state: .stopped
      )
      notifyAppRefresh(via: client)
      emit(
        IPCResponse(ok: true, message: "Cloned \(vm.name)", vm: vm),
        text: "Cloned \(source.emoji) \(source.name) as \(vm.emoji) "
          + "\(vm.name) (\(vm.id.uuidString))",
        json: json
      )

    case .set(let id, var params):
      params.isoPath = params.isoPath.map(absolutePath)
      let vm: VMInfo
      if params.isEjectISOOnly,
        let infoResp = try sendIfRunningChecked(
          IPCRequest(command: .info, identifier: id),
          via: client
        ),
        let running = infoResp.vm,
        [.running, .paused].contains(running.state)
      {
        guard
          let ejectResp = try sendIfRunningChecked(
            IPCRequest(command: .ejectISO, identifier: id),
            via: client
          )
        else { throw VetroError.operation("Vetro closed; try again") }
        vm = try unwrapVM(ejectResp)
      } else {
        let cfg = try VMStore.resolveConfig(
          identifier: id,
          in: try store.loadAll()
        )
        let runtime = VMRuntime(config: cfg, store: store)
        try runtime.updateConfig(try params.apply(to: cfg))
        notifyAppRefresh(via: client)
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
      try control(
        .pause,
        id: id,
        verb: "Paused",
        orElse: try notRunning(id, in: store),
        via: client,
        json: json
      )
    case .resume(let id):
      if let resp = try sendIfRunningChecked(
        IPCRequest(command: .resume, identifier: id),
        via: client
      ) {
        emit(resp, text: resp.message ?? "Resumed \(id)", json: json)
        return
      }
      // A machine saved on quit resumes by opening Vetro, like `start`.
      let cfg = try VMStore.resolveConfig(
        identifier: id,
        in: try store.loadAll()
      )
      guard store.hasSavedState(id: cfg.id) else {
        throw VetroError.operation("\(cfg.name) is not paused")
      }
      try openAppAndSend(
        .resume,
        to: cfg,
        verb: "Resumed",
        store: store,
        client: client,
        json: json
      )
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

    case .shell(let id):
      try runShell(identifier: id, store: store, client: client)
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

  /// Delivers `signals` to `handler` on `queue` instead of their default
  /// action. Cancel the returned sources to stop handling.
  private static func handleSignals(
    _ signals: [Int32],
    on queue: DispatchQueue,
    _ handler: @escaping (Int32) -> Void
  ) -> [DispatchSourceSignal] {
    signals.map { sig in
      signal(sig, SIG_IGN)
      let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
      src.setEventHandler { handler(sig) }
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
    // Vetro.app already strips stale device queries from the replayed recent
    // output; everything from the guest still passes through one sanitizer.
    var sanitizer = TerminalOutputSanitizer(stripDeviceQueries: false)
    var escapeDetector = ConsoleEscapeDetector()
    if !initialOutput.isEmpty {
      let safe = sanitizer.sanitize([UInt8](initialOutput))
      if !safe.isEmpty { _ = POSIXIO.writeAll(fd: STDOUT_FILENO, safe) }
    }

    var buf = [UInt8](repeating: 0, count: 4_096)
    let mask = Int16(POLLIN | POLLHUP | POLLERR)
    var stdinClosed = false
    // Polled in place; stdin (index 1) is dropped from `nfds` after EOF.
    var pfds = [
      pollfd(fd: sockFD, events: Int16(POLLIN), revents: 0),
      pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
    ]

    while true {
      // After piped stdin hits EOF, drain guest output until 300ms idle.
      let timeout: Int32 = stdinClosed ? 300 : -1
      let ready = Darwin.poll(&pfds, stdinClosed ? 1 : 2, timeout)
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

  private static func runShell(
    identifier: String,
    store: VMStore,
    client: IPCClient
  ) throws {
    guard let console = try client.openConsole(identifier: identifier) else {
      throw try notRunning(identifier, in: store)
    }
    let (sockFD, vm, initialOutput) = console
    defer { Darwin.close(sockFD) }

    print(
      "Connected to \(vm.emoji) \(vm.name) "
        + "(press Enter, then ~. to detach, or Ctrl-])."
    )
    fflush(stdout)

    enterRawTerminal()
    defer { restoreTerminal() }
    let sigSources = handleSignals([SIGINT, SIGTERM, SIGHUP], on: signalQueue) {
      VetroCLI.restoreTerminal()
      Darwin._exit(128 + $0)
    }
    defer { for src in sigSources { src.cancel() } }

    let detached = bridgeSanitizedStream(
      fd: sockFD,
      initialOutput: initialOutput
    )
    restoreTerminal()
    print(detached ? "\nDetached." : "\nConnection closed.")
  }

  // MARK: - Helpers

  /// Expands `~` and resolves `path` against the current directory.
  static func absolutePath(_ path: String) -> String {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
      .standardizedFileURL.path
  }

  /// Re-checks `condition` every `interval` until it holds or `timeout`
  /// elapses (never sleeping past the deadline). Returns whether it held.
  static func waitUntil(
    timeout: Duration,
    every interval: Duration,
    _ condition: () -> Bool
  ) -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
      let remaining = deadline - .now
      guard remaining > .zero else { return false }
      Thread.sleep(forTimeInterval: min(interval, remaining) / .seconds(1))
    }
    return true
  }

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
    try openAppAndSend(
      .start,
      to: cfg,
      verb: "Started",
      store: store,
      client: client,
      json: json,
      resolveApp: resolveApp,
      launchApp: launchApp,
      waitTimeout: waitTimeout
    )
  }

  /// Opens Vetro.app (which hosts every machine) and sends it `command`.
  private static func openAppAndSend(
    _ command: IPCCommand,
    to cfg: VMConfig,
    verb: String,
    store: VMStore,
    client: IPCClient,
    json: Bool,
    resolveApp: () -> URL? = { resolveAppBundleURL() },
    launchApp: (URL, URL) throws -> Void = launchCompanionApp,
    waitTimeout: Duration = .seconds(15)
  ) throws {
    // Fail before launching anything if another process holds it.
    if store.isLocked(id: cfg.id) { throw VetroError.inUse(cfg.name) }
    guard let appURL = resolveApp() else {
      throw VetroError.operation("Vetro.app not found. Open Vetro.app first.")
    }
    try launchApp(appURL, store.baseDirectory)

    let listening = waitUntil(timeout: waitTimeout, every: .milliseconds(100)) {
      client.isServerListening()
    }
    guard listening else {
      throw VetroError.operation(
        "Vetro.app is still opening; once it finishes launching, retry "
          + "'vetro \(command.rawValue)'."
      )
    }
    try control(
      command,
      id: cfg.id.uuidString,
      verb: verb,
      orElse: .operation(
        "Vetro.app is not responding. Retry "
          + "'vetro \(command.rawValue) \(cfg.name)'."
      ),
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

  static func stopVM(
    identifier: String,
    force: Bool,
    store: VMStore,
    client: IPCClient,
    json: Bool
  ) throws {
    if let resp = try sendIfRunningChecked(
      IPCRequest(command: force ? .forceStop : .stop, identifier: identifier),
      via: client
    ) {
      emit(resp, text: resp.message ?? "Stopped \(identifier)", json: json)
      return
    }

    let cfg = try VMStore.resolveConfig(
      identifier: identifier,
      in: try store.loadAll()
    )
    if store.hasSavedState(id: cfg.id) {
      guard force else {
        throw VetroError.operation(
          "\(cfg.name) is paused; resume it to shut it down, or use "
            + "--force to discard where it left off"
        )
      }
      try store.discardSavedState(id: cfg.id, name: cfg.name)
      notifyAppRefresh(via: client)
      emit(
        IPCResponse(
          ok: true,
          message: "Stopped \(cfg.name)",
          vm: VMInfo(config: cfg, state: .stopped)
        ),
        text: "Stopped \(cfg.emoji) \(cfg.name)",
        json: json
      )
      return
    }
    throw store.isLocked(id: cfg.id)
      ? VetroError.inUse(cfg.name)
      : VetroError.operation("\(cfg.name) is not running")
  }

  private static func control(
    _ cmd: IPCCommand,
    id: String,
    verb: String,
    orElse unreachable: @autoclosure () throws -> VetroError,
    via client: IPCClient,
    json: Bool
  ) throws {
    guard
      let resp = try sendIfRunningChecked(
        IPCRequest(command: cmd, identifier: id),
        via: client
      )
    else { throw try unreachable() }
    emit(resp, text: resp.message ?? "\(verb) \(id)", json: json)
  }

  /// With Vetro closed nothing runs; resolving still catches a typo and
  /// names the machine.
  private static func notRunning(
    _ id: String,
    in store: VMStore
  ) throws -> VetroError {
    let cfg = try VMStore.resolveConfig(identifier: id, in: try store.loadAll())
    return .operation("\(cfg.name) is not running")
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
    let stateLabel = vm.state.displayName.lowercased()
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
