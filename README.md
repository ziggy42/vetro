# Vetro

Run Linux VMs on macOS, as simple as possible.

* built directly on Apple's [Virtualization framework](https://developer.apple.com/documentation/virtualization)
* includes a CLI designed for humans and agents
* no dependencies
* no background daemons
* ~2 MB download
* Apple Silicon and macOS 26+ only

This is feature complete, for me. If you need more, fork it.

![Vetro Manager and an agent running inside the agents park VM](docs/images/hero.png)

## Install

```bash
brew tap ziggy42/vetro https://github.com/ziggy42/vetro
brew install --cask ziggy42/vetro/vetro
xattr -dr com.apple.quarantine /Applications/Vetro.app
```

Vetro is not signed with an Apple Developer ID (yet?), so macOS may warn on
first launch. `xattr` removes the warning.

## CLI

```bash
vetro --help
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

Docs: https://github.com/ziggy42/vetro/blob/v0.0.2/docs/README.md
```

## Docs

See [docs/README.md](docs/README.md) for more information.

## License

Apache License 2.0. See [LICENSE](LICENSE).
