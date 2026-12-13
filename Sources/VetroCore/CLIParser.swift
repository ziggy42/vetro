import Foundation

/// Parsed `vetro` CLI command.
public enum CLICommand: Sendable, Equatable {
  case help
  case shellHelp
  case version
  case list
  case info(identifier: String)
  case create(CreateVMParams)
  case start(identifier: String)
  case run(identifier: String, headless: Bool)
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
      start <name|emoji|id>              Start a machine in Vetro.app
      run <name|emoji|id> [--headless]   Run a machine directly in this process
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

    Global options:
      --json                             Emit machine-readable JSON output
      -V, --version                      Show Vetro version
      -h, --help                         Show this help message
    """

  public static let shellUsageText = """
    Usage: vetro shell <name|emoji|id>

    Attaches your native macOS terminal to a running machine's Virtio serial
    console (hvc0) over local same-user IPC — works even when offline.
    Press Ctrl-] at any time to detach cleanly without stopping the machine.

    Guest note (Ubuntu Desktop / Linux):
      If no login prompt appears, enable the serial getty once inside the VM:
        sudo systemctl enable --now serial-getty@hvc0
    """

  /// Parses raw CLI arguments (excluding argv[0]).
  public static func parse(_ args: [String]) throws -> CLIInvocation {
    let json = args.contains("--json")
    let sawHelp = args.contains("-h") || args.contains("--help")
    let sawVersion = args.contains("-V") || args.contains("--version")
    let filtered = args.filter {
      $0 != "--json" && $0 != "-h" && $0 != "--help" && $0 != "-V"
        && $0 != "--version"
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
    case "start":
      command = .start(identifier: try parseIdentifier(rest, command: "start"))
    case "run":
      let (id, headless) = try parseIdentifierWithFlag(
        rest,
        command: "run",
        flags: ["--headless"],
        usage: "usage: vetro run <name|id> [--headless]"
      )
      command = .run(identifier: id, headless: headless)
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
}
