# Vetro

A lean, security-first macOS application and CLI for running ARM64 Linux
desktop VMs on Apple Silicon using Apple's native `Virtualization.framework`.

Zero third-party dependencies. Pure Swift (`SwiftUI`, `AppKit`,
`Virtualization`). Compact Optical Glass Manager window, dedicated per-VM
Console windows, and a native macOS Dock right-click menu — zero menu bar
clutter, keeping running machines alive even when windows are closed.

## Security-First Defaults

Every new VM starts with minimal host exposure:

| Capability | Default | Notes |
| --- | --- | --- |
| Clipboard sharing | **OFF** | Opt-in per VM. No Spice agent console device is attached unless enabled. |
| Shared folders | **OFF** | Opt-in per VM, defaulting to **read-only**. Paths are canonicalized and validated against symlinks, traversal, and sensitive host paths (`/`, `/System`, `~`, `~/.ssh`, `Library/Keychains`, `.vetro`, etc.). |
| Microphone input | **OFF** | Opt-in per VM. Audio output is ON by default. |
| Network | **NAT** | Explicit **Isolated (No Network)** mode omits the NIC completely. |
| Storage | **Local `.vetro/` (`0700`)** | All VM configs, sparse disks, EFI NVRAM, and the `0600` IPC socket stay inside `./.vetro/`. |
| Local IPC | **Same-user socket (`0600`)** | `vetro` CLI talks to `Vetro.app` via `.vetro/vetro.sock` with `getpeereid` UID verification and a 64 KiB payload cap. |
| Entitlements | **Minimal** | Both `build/Vetro.app` and `build/vetro` are ad-hoc signed with `Vetro.entitlements` containing only `com.apple.security.virtualization`. |

## Requirements

- Apple Silicon Mac (`arm64`)
- macOS 15.0 or later
- Swift 6 (Xcode or Apple Command Line Tools)

## Quick Start

```bash
# Lint (Google Swift Style, 80-char strict), build, and run unit tests
make check

# Build and ad-hoc sign ./build/Vetro.app and ./build/vetro (release)
make bundle

# Launch Vetro GUI
open ./build/Vetro.app
```

Or build and run a debug bundle in one step:

```bash
make run
```

## CLI (`build/vetro`)

The `vetro` CLI works both interactively and with `--json` for scripts and AI
agents. When `Vetro.app` is running, commands control live GUI machines over
`.vetro/vetro.sock`; `vetro run` also supports standalone headless execution
without `Vetro.app` open.

```bash
./build/vetro list [--json]
./build/vetro info <name|emoji|id> [--json]
./build/vetro create "Ubuntu" --iso /path/to/ubuntu-arm64.iso [--emoji 🐧] \
  [--cpus 4] [--memory 4] [--disk 40] [--offline] [--clipboard] [--json]
./build/vetro start <name|emoji|id> [--json]     # starts inside running Vetro.app
./build/vetro run <name|emoji|id> [--headless]   # standalone runner (interactive hvc0 console on TTY; Ctrl-] to stop)
./build/vetro shell <name|emoji|id>              # native terminal shell (Ctrl-] to detach)
./build/vetro pause <name|emoji|id> [--json]
./build/vetro resume <name|emoji|id> [--json]
./build/vetro stop <name|emoji|id> [--force] [--json]
./build/vetro delete <name|emoji|id> [--yes] [--json]
```

## Local Data Layout

Vetro stores all VM runtime data strictly inside the local `.vetro/` directory
(gitignored) — it never writes outside the project directory unless
`VETRO_DATA_DIR` is explicitly set:

```text
.vetro/                  # mode 0700
├── vetro.sock           # mode 0600 (active while Vetro.app is running)
└── vms/
    └── <uuid>/          # mode 0700
        ├── config.json  # atomic write, mode 0600
        ├── disk.img     # grows on demand, mode 0600
        └── nvram.bin    # per-VM EFI variable store, mode 0600
```

## Guest Tips (ARM64 Linux Desktop)

- **Supported ARM64 guests**: Tested with ARM64 Linux desktops (Ubuntu, Debian,
  Fedora, Alpine). FreeBSD/arm64 on Apple `Virtualization.framework` requires
  FreeBSD 16-CURRENT (FreeBSD 15.1-RELEASE stalls upstream under Apple VZ).
- **Booting an ISO**: Choose any ARM64 Linux Desktop `.iso` or `.img` from
  anywhere on your Mac in the New Machine dialog or `--iso`. Vetro inspects
  ISO 9660 headers to warn upfront if an x86_64 or 32-bit x86 image is
  selected. After installation finishes, eject the ISO in Settings.
- **Mounting opt-in shared folders** (when enabled in VM Settings):
  ```bash
  sudo mkdir -p /mnt/vetro
  sudo mount -t virtiofs vetro /mnt/vetro
  ```
- **Native terminal shell (`vetro shell`)**: Works even on offline/isolated VMs
  over Virtio serial (`hvc0`). On Ubuntu Desktop, enable the serial login
  prompt once inside the guest:
  ```bash
  sudo systemctl enable --now serial-getty@hvc0
  ```
- **Opt-in clipboard sharing** (when enabled in VM Settings):
  Requires `spice-vdagent` installed inside the machine.

## Project Structure

- `Sources/VetroCore/` — Core models, ISO architecture inspector, security
  validator, disk manager, local VM store, `VZVirtualMachineConfiguration`
  builder, observable runtime/manager, same-user Unix-socket IPC, and CLI
  argument parser.
- `Sources/VetroApp/` — Native macOS SwiftUI + AppKit interface and
  `VZVirtualMachineView` console.
- `Sources/VetroCLI/` — Standalone `vetro` command-line interface.
- `Tests/VetroCoreTests/` — Unit tests covering secure defaults, ISO
  architecture detection, path/input validation, sparse disks, store
  permissions, IPC security/round-trips, CLI parsing, and VM configuration.
- `scripts/bundle.sh` — Builds, assembles, and ad-hoc signs `./build/Vetro.app`
  and `./build/vetro`.
- `scripts/check.sh` — Runs `swift format lint --strict`, `swift build`, and
  `swift test`.
- `Vetro.entitlements` — Minimal virtualization-only entitlement plist.

## License

Vetro is licensed under the [Apache License 2.0](LICENSE).
