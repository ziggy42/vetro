import Foundation

/// Parameters for `vetro create`.
public struct CreateVMParams: Sendable, Equatable {
  public let name: String
  public let emoji: String?
  public var isoPath: String
  public let cpuCount: Int?
  public let memoryGiB: Int?
  public let diskSizeGiB: Int?
  public let clipboardSharing: Bool?
  public let networkMode: NetworkMode?

  public init(
    name: String,
    emoji: String? = nil,
    isoPath: String,
    cpuCount: Int? = nil,
    memoryGiB: Int? = nil,
    diskSizeGiB: Int? = nil,
    clipboardSharing: Bool? = nil,
    networkMode: NetworkMode? = nil
  ) {
    self.name = name
    self.emoji = emoji
    self.isoPath = isoPath
    self.cpuCount = cpuCount
    self.memoryGiB = memoryGiB
    self.diskSizeGiB = diskSizeGiB
    self.clipboardSharing = clipboardSharing
    self.networkMode = networkMode
  }

  public func makeConfig() throws -> VMConfig {
    let iso = try SecurityValidator.validateISOPath(isoPath)
    var cfg = VMConfig.makeDefault(
      name: name,
      emoji: emoji ?? "🐧",
      isoPath: iso.path
    )
    if let cpuCount { cfg.cpuCount = cpuCount }
    if let memoryGiB { cfg.memoryGiB = memoryGiB }
    if let diskSizeGiB { cfg.diskSizeGiB = diskSizeGiB }
    if let clipboardSharing { cfg.security.clipboardSharing = clipboardSharing }
    if let networkMode { cfg.security.networkMode = networkMode }
    try SecurityValidator.validateConfig(cfg)
    return cfg
  }
}

/// Parameters for `vetro set`.
public struct UpdateVMParams: Sendable, Equatable {
  public var name: String?
  public var emoji: String?
  public var cpuCount: Int?
  public var memoryGiB: Int?
  public var diskSizeGiB: Int?
  public var isoPath: String?
  public var ejectISO: Bool
  public var clipboardSharing: Bool?
  public var networkMode: NetworkMode?
  public var audioOutputEnabled: Bool?
  public var microphoneEnabled: Bool?

  public init(
    name: String? = nil,
    emoji: String? = nil,
    cpuCount: Int? = nil,
    memoryGiB: Int? = nil,
    diskSizeGiB: Int? = nil,
    isoPath: String? = nil,
    ejectISO: Bool = false,
    clipboardSharing: Bool? = nil,
    networkMode: NetworkMode? = nil,
    audioOutputEnabled: Bool? = nil,
    microphoneEnabled: Bool? = nil
  ) {
    self.name = name
    self.emoji = emoji
    self.cpuCount = cpuCount
    self.memoryGiB = memoryGiB
    self.diskSizeGiB = diskSizeGiB
    self.isoPath = isoPath
    self.ejectISO = ejectISO
    self.clipboardSharing = clipboardSharing
    self.networkMode = networkMode
    self.audioOutputEnabled = audioOutputEnabled
    self.microphoneEnabled = microphoneEnabled
  }

  public var isEmpty: Bool {
    name == nil && emoji == nil && cpuCount == nil && memoryGiB == nil
      && diskSizeGiB == nil && isoPath == nil && !ejectISO
      && clipboardSharing == nil && networkMode == nil
      && audioOutputEnabled == nil && microphoneEnabled == nil
  }

  public var isEjectISOOnly: Bool {
    ejectISO && name == nil && emoji == nil && cpuCount == nil
      && memoryGiB == nil && diskSizeGiB == nil && isoPath == nil
      && clipboardSharing == nil && networkMode == nil
      && audioOutputEnabled == nil && microphoneEnabled == nil
  }

  public func apply(to base: VMConfig) throws -> VMConfig {
    var cfg = base
    if let name { cfg.name = name }
    if let emoji { cfg.emoji = emoji }
    if let cpuCount { cfg.cpuCount = cpuCount }
    if let memoryGiB { cfg.memoryGiB = memoryGiB }
    if let diskSizeGiB { cfg.diskSizeGiB = diskSizeGiB }
    if ejectISO {
      cfg.isoPath = nil
    } else if let isoPath {
      cfg.isoPath = try SecurityValidator.validateISOPath(isoPath).path
    }
    if let clipboardSharing { cfg.security.clipboardSharing = clipboardSharing }
    if let networkMode { cfg.security.networkMode = networkMode }
    if let audioOutputEnabled {
      cfg.security.audioOutputEnabled = audioOutputEnabled
    }
    if let microphoneEnabled {
      cfg.security.microphoneEnabled = microphoneEnabled
    }
    return cfg
  }
}

/// Parsed `vetro` CLI command.
public enum CLICommand: Sendable, Equatable {
  case help
  case shellHelp
  case version
  case list
  case info(identifier: String)
  case create(CreateVMParams)
  case set(identifier: String, params: UpdateVMParams)
  case start(identifier: String)
  case run(identifier: String)
  case shell(identifier: String)
  case pause(identifier: String)
  case resume(identifier: String)
  case stop(identifier: String, force: Bool)
  case delete(identifier: String, confirmed: Bool)
}

/// Complete parsed invocation of the `vetro` CLI.
public struct CLIInvocation: Sendable, Equatable {
  public let command: CLICommand
  public let json: Bool

  public init(command: CLICommand, json: Bool) {
    self.command = command
    self.json = json
  }
}

/// Usage/syntax error produced by `CLIParser` (maps to exit code 2).
public struct CLIUsageError: LocalizedError, Sendable, Equatable {
  public let message: String
  public init(_ message: String) { self.message = message }
  public var errorDescription: String? { message }
}

/// Hand-written, zero-dependency argument parser for the `vetro` CLI.
public enum CLIParser: Sendable {
  public static let usageText = """
    Usage: vetro <command> [options]

    Commands:
      list                               List all virtual machines
      info <name|emoji|id>               Show details for a machine
      create <name> --iso <path>         Create a new machine
      set <name|emoji|id> [options]      Update a machine's settings
      start <name|emoji|id>              Start a machine in Vetro.app
      run <name|emoji|id>                Run headless in this terminal (serial)
      shell <name|emoji|id>              Attach native terminal to VM console
      pause <name|emoji|id>              Pause a running machine
      resume <name|emoji|id>             Resume a paused machine
      stop <name|emoji|id> [--force]     Stop a running machine
      delete <name|emoji|id> [--yes]     Delete a machine and its disk

    Create options:
      --iso <path>                       Boot installer ISO/IMG (required)
      --emoji <emoji>                    Badge emoji (default: 🐧)
      --cpus <n>                         CPU core count
      --memory <gb>                      Memory size in GiB
      --disk <gb>                        Disk capacity in GiB (default: 40)
      --offline                          Disable networking (isolated mode)
      --clipboard                        Enable host/guest clipboard sharing

    Set options:
      --name <name>                      Rename the machine
      --emoji <emoji>                    Change badge emoji
      --cpus <n>                         CPU core count (stopped VM)
      --memory <gb>                      Memory size in GiB (stopped VM)
      --disk <gb>                        Grow disk capacity in GiB (stopped VM)
      --iso <path>                       Attach/change installer ISO/IMG
      --eject-iso                        Eject installer ISO/IMG
      --clipboard / --no-clipboard       Toggle host/guest clipboard sharing
      --online / --offline               Toggle Shared (NAT) vs Isolated network
      --audio / --no-audio               Toggle audio output
      --mic / --no-mic                   Toggle microphone input

    Global options:
      --json                             Emit machine-readable JSON output
      -V, --version                      Show Vetro version
      -h, --help                         Show this help message

    Docs: \(VetroVersion.docsURL)
    """

  public static let shellUsageText = """
    Usage: vetro shell <name|emoji|id>

    Attaches your native macOS terminal to a running machine's Virtio serial
    console (hvc0) over local same-user IPC — works even when offline.
    Press Enter then ~. (or Ctrl-]) at any time to detach cleanly without
    stopping the machine.

    Guest notes (Linux serial console):
      If no login prompt appears, enable the serial getty once inside the VM:
        sudo systemctl enable --now serial-getty@hvc0
      If long lines wrap at column 80 after attaching or resizing your terminal,
      sync the serial size inside the guest with:
        resize   (or: stty rows $(tput lines) cols $(tput cols))
    """

  private static let valueOptions: Set<String> = [
    "--name", "--emoji", "--iso", "--cpus", "--memory", "--disk",
  ]

  /// Parses raw CLI arguments (excluding argv[0]).
  public static func parse(_ args: [String]) throws -> CLIInvocation {
    var json = false
    var sawHelp = false
    var sawVersion = false
    var filtered: [String] = []
    var skipNext = false

    for arg in args {
      if skipNext {
        filtered.append(arg)
        skipNext = false
        continue
      }
      switch arg {
      case "--json": json = true
      case "-h", "--help": sawHelp = true
      case "-V", "--version": sawVersion = true
      default:
        filtered.append(arg)
        if valueOptions.contains(arg) { skipNext = true }
      }
    }

    if sawHelp {
      return CLIInvocation(
        command: filtered.first == "shell" ? .shellHelp : .help,
        json: json
      )
    }
    if sawVersion {
      guard filtered.isEmpty else {
        throw CLIUsageError("unexpected arguments for '--version'")
      }
      return CLIInvocation(command: .version, json: json)
    }
    guard let subcommand = filtered.first else {
      return CLIInvocation(command: .help, json: json)
    }
    let rest = Array(filtered.dropFirst())

    let command: CLICommand
    switch subcommand {
    case "help":
      command = rest.first == "shell" ? .shellHelp : .help
    case "list":
      guard rest.isEmpty else {
        throw CLIUsageError("unexpected arguments for 'list'")
      }
      command = .list
    case "info":
      command = .info(identifier: try parseIdentifier(rest, command: "info"))
    case "create":
      command = .create(try parseCreate(rest))
    case "set":
      let (id, params) = try parseSet(rest)
      command = .set(identifier: id, params: params)
    case "start":
      command = .start(identifier: try parseIdentifier(rest, command: "start"))
    case "run":
      command = .run(identifier: try parseIdentifier(rest, command: "run"))
    case "shell":
      command = .shell(identifier: try parseIdentifier(rest, command: "shell"))
    case "pause":
      command = .pause(identifier: try parseIdentifier(rest, command: "pause"))
    case "resume":
      command = .resume(
        identifier: try parseIdentifier(rest, command: "resume"))
    case "stop":
      let (id, force) = try parseIdentifierWithFlag(
        rest,
        command: "stop",
        flags: ["--force", "-f"],
        usage: "usage: vetro stop <name|id> [--force]"
      )
      command = .stop(identifier: id, force: force)
    case "delete":
      let (id, confirmed) = try parseIdentifierWithFlag(
        rest,
        command: "delete",
        flags: ["--yes", "-y"],
        usage: "usage: vetro delete <name|id> [--yes]"
      )
      command = .delete(identifier: id, confirmed: confirmed)
    default:
      throw CLIUsageError(
        "unknown command '\(subcommand)'; run 'vetro --help' for usage"
      )
    }
    return CLIInvocation(command: command, json: json)
  }

  private static func parseIdentifier(
    _ args: [String],
    command: String
  ) throws -> String {
    try parseIdentifierWithFlag(
      args,
      command: command,
      flags: [],
      usage: "usage: vetro \(command) <name|id>"
    ).0
  }

  private static func parseIdentifierWithFlag(
    _ args: [String],
    command: String,
    flags: Set<String>,
    usage: String
  ) throws -> (String, Bool) {
    var identifier: String?
    var flagSet = false
    for arg in args {
      if flags.contains(arg) {
        flagSet = true
      } else if arg.hasPrefix("-") {
        throw CLIUsageError("unknown option '\(arg)' for '\(command)'")
      } else if identifier == nil {
        identifier = arg
      } else {
        throw CLIUsageError(
          "unexpected extra argument '\(arg)' for '\(command)'")
      }
    }
    guard let id = identifier else { throw CLIUsageError(usage) }
    return (id, flagSet)
  }

  private static func parseCreate(_ args: [String]) throws -> CreateVMParams {
    var name: String?
    var isoPath: String?
    var emoji: String?
    var cpus: Int?
    var memory: Int?
    var disk: Int?
    var offline = false
    var clipboard = false

    var iter = args.makeIterator()
    func next(_ flag: String) throws -> String {
      guard let value = iter.next() else {
        throw CLIUsageError("missing value for \(flag)")
      }
      return value
    }
    func nextInt(_ flag: String) throws -> Int {
      let raw = try next(flag)
      guard let value = Int(raw) else {
        throw CLIUsageError("invalid integer '\(raw)' for \(flag)")
      }
      return value
    }

    while let arg = iter.next() {
      switch arg {
      case "--iso": isoPath = try next(arg)
      case "--emoji": emoji = try next(arg)
      case "--cpus": cpus = try nextInt(arg)
      case "--memory": memory = try nextInt(arg)
      case "--disk": disk = try nextInt(arg)
      case "--offline": offline = true
      case "--clipboard": clipboard = true
      default:
        if arg.hasPrefix("-") {
          throw CLIUsageError("unknown option '\(arg)' for 'create'")
        }
        guard name == nil else {
          throw CLIUsageError("unexpected extra argument '\(arg)' for 'create'")
        }
        name = arg
      }
    }

    guard let vmName = name, !vmName.isEmpty else {
      throw CLIUsageError("usage: vetro create <name> --iso <path> [options]")
    }
    guard let iso = isoPath, !iso.isEmpty else {
      throw CLIUsageError("missing required option --iso <path>")
    }
    return CreateVMParams(
      name: vmName,
      emoji: emoji,
      isoPath: iso,
      cpuCount: cpus,
      memoryGiB: memory,
      diskSizeGiB: disk,
      clipboardSharing: clipboard,
      networkMode: offline ? NetworkMode.none : NetworkMode.nat
    )
  }

  private static func parseSet(
    _ args: [String]
  ) throws -> (String, UpdateVMParams) {
    var identifier: String?
    var params = UpdateVMParams()
    var iter = args.makeIterator()

    func next(_ flag: String) throws -> String {
      guard let value = iter.next() else {
        throw CLIUsageError("missing value for \(flag)")
      }
      return value
    }
    func nextInt(_ flag: String) throws -> Int {
      let raw = try next(flag)
      guard let value = Int(raw) else {
        throw CLIUsageError("invalid integer '\(raw)' for \(flag)")
      }
      return value
    }
    func setToggle<T: Equatable>(
      _ slot: inout T?,
      to value: T,
      conflict: String
    ) throws {
      if let existing = slot, existing != value {
        throw CLIUsageError("conflicting options: \(conflict)")
      }
      slot = value
    }

    while let arg = iter.next() {
      switch arg {
      case "--name": params.name = try next(arg)
      case "--emoji": params.emoji = try next(arg)
      case "--cpus": params.cpuCount = try nextInt(arg)
      case "--memory": params.memoryGiB = try nextInt(arg)
      case "--disk": params.diskSizeGiB = try nextInt(arg)
      case "--iso": params.isoPath = try next(arg)
      case "--eject-iso": params.ejectISO = true
      case "--clipboard":
        try setToggle(
          &params.clipboardSharing, to: true,
          conflict: "--clipboard and --no-clipboard")
      case "--no-clipboard":
        try setToggle(
          &params.clipboardSharing, to: false,
          conflict: "--clipboard and --no-clipboard")
      case "--offline":
        try setToggle(
          &params.networkMode, to: NetworkMode.none,
          conflict: "--offline and --online")
      case "--online":
        try setToggle(
          &params.networkMode, to: NetworkMode.nat,
          conflict: "--offline and --online")
      case "--audio":
        try setToggle(
          &params.audioOutputEnabled, to: true,
          conflict: "--audio and --no-audio")
      case "--no-audio":
        try setToggle(
          &params.audioOutputEnabled, to: false,
          conflict: "--audio and --no-audio")
      case "--mic":
        try setToggle(
          &params.microphoneEnabled, to: true, conflict: "--mic and --no-mic")
      case "--no-mic":
        try setToggle(
          &params.microphoneEnabled, to: false, conflict: "--mic and --no-mic")
      default:
        if arg.hasPrefix("-") {
          throw CLIUsageError("unknown option '\(arg)' for 'set'")
        }
        guard identifier == nil else {
          throw CLIUsageError("unexpected extra argument '\(arg)' for 'set'")
        }
        identifier = arg
      }
    }

    guard let id = identifier, !id.isEmpty else {
      throw CLIUsageError("usage: vetro set <name|emoji|id> [options]")
    }
    if params.isoPath != nil && params.ejectISO {
      throw CLIUsageError("cannot combine --iso and --eject-iso")
    }
    guard !params.isEmpty else {
      throw CLIUsageError(
        "specify at least one option to update; run 'vetro --help' for usage"
      )
    }
    return (id, params)
  }

  /// Formats `vetro list` as a clean 4-column space-aligned table (accounting
  /// for 2-cell emoji terminal widths).
  public static func formatTable(_ vms: [VMInfo]) -> String {
    guard !vms.isEmpty else { return "No machines." }
    let header = ["NAME", "STATE", "IP ADDRESS", "ID"]
    let rows: [[String]] =
      [header]
      + vms.map { vm in
        [
          "\(vm.emoji) \(vm.name)",
          vm.runningExternally ? "running (cli)" : vm.state,
          vm.ipAddress ?? "-",
          vm.id.uuidString,
        ]
      }

    var widths = [0, 0, 0, 0]
    for row in rows {
      for i in 0..<3 {
        widths[i] = max(widths[i], displayWidth(row[i]))
      }
    }

    return rows.map { row in
      var line = ""
      for i in 0..<3 {
        let pad = max(0, widths[i] - displayWidth(row[i]))
        line += row[i] + String(repeating: " ", count: pad + 2)
      }
      line += row[3]
      return line
    }.joined(separator: "\n")
  }

  /// Estimates terminal cell width for a string (emoji and CJK wide glyphs = 2).
  internal static func displayWidth(_ text: String) -> Int {
    var total = 0
    for ch in text {
      let scalars = ch.unicodeScalars
      if scalars.contains(where: {
        $0.properties.isEmojiPresentation || $0.value == 0xFE0F
          || isEastAsianWide($0.value)
      }) {
        total += 2
      } else if let first = scalars.first,
        first.properties.generalCategory == .nonspacingMark
          || first.properties.generalCategory == .format
      {
        continue
      } else {
        total += 1
      }
    }
    return total
  }

  private static func isEastAsianWide(_ v: UInt32) -> Bool {
    (0x1100...0x115F).contains(v) || (0x2E80...0xA4CF).contains(v)
      || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v)
      || (0xFE10...0xFE6F).contains(v) || (0xFF00...0xFF60).contains(v)
      || (0xFFE0...0xFFE6).contains(v) || (0x20000...0x2FFFD).contains(v)
      || (0x30000...0x3FFFD).contains(v)
  }
}
