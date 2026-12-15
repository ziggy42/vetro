import Foundation
import VetroCore

/// Parameters for `vetro create`.
struct CreateVMParams: Sendable, Equatable {
  var name: String
  var emoji: String? = nil
  var isoPath: String
  var cpuCount: Int? = nil
  var memoryGiB: Int? = nil
  var diskSizeGiB: Int? = nil
  var clipboardSharing: Bool? = nil
  var networkMode: NetworkMode? = nil

  func makeConfig() throws -> VMConfig {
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
struct UpdateVMParams: Sendable, Equatable {
  var name: String? = nil
  var emoji: String? = nil
  var cpuCount: Int? = nil
  var memoryGiB: Int? = nil
  var diskSizeGiB: Int? = nil
  var isoPath: String? = nil
  var ejectISO = false
  var clipboardSharing: Bool? = nil
  var networkMode: NetworkMode? = nil
  var audioOutputEnabled: Bool? = nil
  var microphoneEnabled: Bool? = nil

  var isEmpty: Bool { self == UpdateVMParams() }
  var isEjectISOOnly: Bool { self == UpdateVMParams(ejectISO: true) }

  func apply(to base: VMConfig) throws -> VMConfig {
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
enum CLICommand: Sendable, Equatable {
  case help
  case shellHelp
  case version
  case list
  case info(identifier: String)
  case create(CreateVMParams)
  case clone(identifier: String, name: String?)
  case set(identifier: String, params: UpdateVMParams)
  case start(identifier: String)
  case shell(identifier: String)
  case pause(identifier: String)
  case resume(identifier: String)
  case stop(identifier: String, force: Bool)
  case delete(identifier: String, confirmed: Bool)
}

/// Complete parsed invocation of the `vetro` CLI.
struct CLIInvocation: Sendable, Equatable {
  let command: CLICommand
  let json: Bool
}

/// Usage/syntax error produced by `CLIParser` (maps to exit code 2).
struct CLIUsageError: LocalizedError, Sendable, Equatable {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

/// Hand-written, zero-dependency argument parser for the `vetro` CLI.
enum CLIParser: Sendable {
  static let usageText = """
    Usage: vetro <command> [options]

    Commands:
      list                               List all virtual machines
      info <name|emoji|id>               Show details for a machine
      create <name> --iso <path>         Create a new machine
      clone <name|emoji|id> [--name <n>] Instantly copy a stopped machine
      set <name|emoji|id> [options]      Update a machine's settings
      start <name|emoji|id>              Start in Vetro.app (launches if needed)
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

  static let shellUsageText = """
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
  static func parse(_ args: [String]) throws -> CLIInvocation {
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
    case "clone":
      command = try parseClone(rest)
    case "set":
      let (id, params) = try parseSet(rest)
      command = .set(identifier: id, params: params)
    case "start":
      command = .start(identifier: try parseIdentifier(rest, command: "start"))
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
    var reader = ArgReader(args, command: command)
    var flagSet = false
    while let arg = reader.next() {
      if flags.contains(arg) {
        flagSet = true
      } else {
        try reader.positional(arg)
      }
    }
    guard let id = reader.positional else { throw CLIUsageError(usage) }
    return (id, flagSet)
  }

  /// Walks option arguments, reading flag values and the one positional.
  private struct ArgReader {
    let command: String
    var iter: IndexingIterator<[String]>
    var positional: String?

    init(_ args: [String], command: String) {
      self.command = command
      self.iter = args.makeIterator()
    }

    mutating func next() -> String? { iter.next() }

    mutating func value(_ flag: String) throws -> String {
      guard let value = iter.next() else {
        throw CLIUsageError("missing value for \(flag)")
      }
      return value
    }

    mutating func int(_ flag: String) throws -> Int {
      let raw = try value(flag)
      guard let value = Int(raw) else {
        throw CLIUsageError("invalid integer '\(raw)' for \(flag)")
      }
      return value
    }

    /// Accepts `arg` as the single positional, rejecting unknown options.
    mutating func positional(_ arg: String) throws {
      if arg.hasPrefix("-") {
        throw CLIUsageError("unknown option '\(arg)' for '\(command)'")
      }
      guard positional == nil else {
        throw CLIUsageError(
          "unexpected extra argument '\(arg)' for '\(command)'")
      }
      positional = arg
    }
  }

  private static func parseClone(_ args: [String]) throws -> CLICommand {
    var reader = ArgReader(args, command: "clone")
    var name: String?
    while let arg = reader.next() {
      if arg == "--name" {
        name = try reader.value(arg)
      } else {
        try reader.positional(arg)
      }
    }
    guard let id = reader.positional else {
      throw CLIUsageError("usage: vetro clone <name|id> [--name <name>]")
    }
    return .clone(identifier: id, name: name)
  }

  private static func parseCreate(_ args: [String]) throws -> CreateVMParams {
    var reader = ArgReader(args, command: "create")
    var isoPath: String?
    var params = CreateVMParams(name: "", isoPath: "")
    var offline = false
    var clipboard = false

    while let arg = reader.next() {
      switch arg {
      case "--iso": isoPath = try reader.value(arg)
      case "--emoji": params.emoji = try reader.value(arg)
      case "--cpus": params.cpuCount = try reader.int(arg)
      case "--memory": params.memoryGiB = try reader.int(arg)
      case "--disk": params.diskSizeGiB = try reader.int(arg)
      case "--offline": offline = true
      case "--clipboard": clipboard = true
      default: try reader.positional(arg)
      }
    }

    guard let name = reader.positional, !name.isEmpty else {
      throw CLIUsageError("usage: vetro create <name> --iso <path> [options]")
    }
    guard let iso = isoPath, !iso.isEmpty else {
      throw CLIUsageError("missing required option --iso <path>")
    }
    params.name = name
    params.isoPath = iso
    params.clipboardSharing = clipboard
    params.networkMode = offline ? NetworkMode.none : NetworkMode.nat
    return params
  }

  private static func parseSet(
    _ args: [String]
  ) throws -> (String, UpdateVMParams) {
    var reader = ArgReader(args, command: "set")
    var params = UpdateVMParams()

    func toggle<T: Equatable>(
      _ slot: inout T?,
      _ value: T,
      _ on: String,
      _ off: String
    ) throws {
      if let existing = slot, existing != value {
        throw CLIUsageError("conflicting options: \(on) and \(off)")
      }
      slot = value
    }

    while let arg = reader.next() {
      switch arg {
      case "--name": params.name = try reader.value(arg)
      case "--emoji": params.emoji = try reader.value(arg)
      case "--cpus": params.cpuCount = try reader.int(arg)
      case "--memory": params.memoryGiB = try reader.int(arg)
      case "--disk": params.diskSizeGiB = try reader.int(arg)
      case "--iso": params.isoPath = try reader.value(arg)
      case "--eject-iso": params.ejectISO = true
      case "--clipboard", "--no-clipboard":
        try toggle(
          &params.clipboardSharing, arg == "--clipboard",
          "--clipboard", "--no-clipboard")
      case "--offline", "--online":
        try toggle(
          &params.networkMode, arg == "--online" ? .nat : NetworkMode.none,
          "--offline", "--online")
      case "--audio", "--no-audio":
        try toggle(
          &params.audioOutputEnabled, arg == "--audio",
          "--audio", "--no-audio")
      case "--mic", "--no-mic":
        try toggle(
          &params.microphoneEnabled, arg == "--mic", "--mic", "--no-mic")
      default: try reader.positional(arg)
      }
    }

    guard let id = reader.positional, !id.isEmpty else {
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
  static func formatTable(_ vms: [VMInfo]) -> String {
    guard !vms.isEmpty else { return "No machines." }
    let header = ["NAME", "STATE", "IP ADDRESS", "ID"]
    let rows: [[String]] =
      [header]
      + vms.map { vm in
        [
          "\(vm.emoji) \(vm.name)",
          vm.state.displayName.lowercased(),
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
  static func displayWidth(_ text: String) -> Int {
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
