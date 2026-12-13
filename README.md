# Vetro

Lean, zero-dependency ARM64 virtual machine manager and CLI for macOS using
Apple's native `Virtualization.framework`.

**~5 MB** pure Swift (`SwiftUI`, `AppKit`, `Virtualization`). **Zero
third-party dependencies.** Requires an **Apple Silicon Mac (`arm64`)** running
**macOS 26 (Tahoe) or later** and **ARM64 Linux** guest images.

![Vetro Optical Glass Manager in Light and Dark mode](docs/images/hero.png)

## Why Vetro

- **Native & lightweight**: Pure Swift targeting Apple's
  `Virtualization.framework` directly — no Electron, no QEMU, no background
  daemons, and zero external SwiftPM packages.
- **Minimal host exposure**: Every new machine starts with clipboard sharing
  OFF, shared folders OFF, microphone OFF, and an optional offline mode that
  omits the virtual NIC completely.
- **Calm macOS UX**: Compact Optical Glass Manager window with drag-and-drop
  `.iso`/`.img` creation, dedicated per-VM Console windows with edge-to-edge
  Full Screen, and a native Dock right-click menu (zero menu bar clutter,
  keeping running machines alive when windows close).
- **Scriptable & terminal-native**: Bundled `vetro` CLI with `--json` output,
  standalone headless execution (`vetro run`), and a native serial terminal
  (`vetro shell` over `hvc0`) that works even on air-gapped VMs.

![ARM64 Ubuntu Desktop running in a Vetro Console window](docs/images/console.png)

## Requirements

- **Apple Silicon Mac** (`arm64`)
- **macOS 26 (Tahoe)** or later
- **ARM64 Linux** installer image (`.iso` or `.img` — tested with Ubuntu,
  Debian, Fedora, and Alpine)

## Download & Install

### Option 1: Homebrew (Recommended)

Installs `Vetro.app` into `/Applications` and links the `vetro` CLI onto your
`PATH`:

```bash
brew tap ziggy42/vetro https://github.com/ziggy42/vetro
brew install --cask ziggy42/vetro/vetro
xattr -dr com.apple.quarantine /Applications/Vetro.app
```

Verify the CLI:

```bash
vetro --version
```

To upgrade later:

```bash
brew upgrade --cask vetro
xattr -dr com.apple.quarantine /Applications/Vetro.app
```

To uninstall completely (removes `Vetro.app`, `vetro` CLI, `~/.vetro/`, and
preferences):

```bash
brew uninstall --cask --zap vetro
```

> **Gatekeeper note:** Vetro is ad-hoc signed and not notarized with a paid
> Apple Developer ID, so macOS may warn that it cannot be verified on
> downloaded builds. Clear the quarantine attribute once with
> `xattr -dr com.apple.quarantine /Applications/Vetro.app`, allow it via
> **System Settings → Privacy & Security → Open Anyway**, or build from source
> in seconds with zero dependencies.

### Option 2: Direct Download (`.dmg` / `.zip`)

Download the latest release from
[GitHub Releases](https://github.com/ziggy42/vetro/releases/latest):

- `Vetro-0.0.1-arm64.dmg` — Drag `Vetro.app` into `/Applications`
- `Vetro-0.0.1-arm64.zip` — Zipped `Vetro.app` bundle for scripts / `curl`
- `SHA256SUMS.txt` — Verify downloads with `shasum -a 256 -c SHA256SUMS.txt`

Clear quarantine once after moving `Vetro.app` to `/Applications`:

```bash
xattr -dr com.apple.quarantine /Applications/Vetro.app
```

To put the bundled `vetro` CLI on your `PATH`:

```bash
ln -sf /Applications/Vetro.app/Contents/Helpers/vetro /usr/local/bin/vetro
vetro --version
```

*(Prefix with `sudo` if `/usr/local/bin` is root-owned, or symlink into
`~/.local/bin/vetro`.)*

### Option 3: Build from Source

Requires Xcode or Apple Command Line Tools (`xcode-select --install`):

```bash
git clone https://github.com/ziggy42/vetro.git && cd vetro && make bundle
```

This builds and locally signs `./build/Vetro.app` (with `vetro` embedded) and
`./build/vetro` with no quarantine attribute. Copy `./build/Vetro.app` to
`/Applications` or launch it directly with `open ./build/Vetro.app`.

## Defaults

Every new VM starts with minimal host exposure:

| Capability | Default | Notes |
| --- | --- | --- |
| Clipboard sharing | **OFF** | Opt-in per VM. No Spice agent console device is attached unless enabled. |
| Shared folders | **OFF** | Opt-in per VM, defaulting to **read-only**. VirtioFS is never attached when empty. Paths are canonicalized and validated against symlinks, traversal, and sensitive host paths (`/`, `/System`, `~`, `~/.ssh`, `Library`, `~/.vetro`, etc.). |
| Microphone input | **OFF** | Opt-in per VM. Audio output is ON by default. |
| Network | **NAT** | Explicit **Isolated (No Network)** mode omits the NIC completely. |
| Storage | **`~/.vetro/` (`0700`)** | All VM configs, sparse disks, EFI NVRAM, and the `0600` IPC socket stay inside a private `0700` directory. |
| Local IPC | **Same-user socket (`0600`)** | `vetro` CLI talks to `Vetro.app` via `vetro.sock` with mutual `getpeereid` UID verification and a 64 KiB payload cap. |
| Entitlements | **Minimal** | Signed with `Vetro.entitlements` containing only `com.apple.security.virtualization`. |

## CLI Usage

The `vetro` CLI works interactively and with `--json` for scripts and AI
agents. When `Vetro.app` is running, commands control live GUI machines over
local Unix-socket IPC; `vetro run` runs a machine directly in your terminal
over serial (no GUI).

```bash
vetro --version
vetro list [--json]
vetro info <name|emoji|id> [--json]
vetro create "Ubuntu" --iso /path/to/ubuntu-arm64.iso [--emoji 🐧] \
  [--cpus 4] [--memory 4] [--disk 40] [--offline] [--clipboard] [--json]
vetro set <name|emoji|id> [--name <name>] [--emoji <emoji>] \
  [--cpus <n>] [--memory <gb>] [--disk <gb>] \
  [--iso <path> | --eject-iso] \
  [--clipboard | --no-clipboard] [--online | --offline] \
  [--audio | --no-audio] [--mic | --no-mic] [--json]
vetro start <name|emoji|id> [--json]     # start in Vetro.app (GUI)
vetro run <name|emoji|id> [--headless]   # run in this terminal (serial, no GUI; ~. or Ctrl-] to stop; --headless omits GPU)
vetro shell <name|emoji|id>              # attach terminal to running VM's hvc0 console (~. or Ctrl-] to detach)
vetro pause <name|emoji|id> [--json]
vetro resume <name|emoji|id> [--json]
vetro stop <name|emoji|id> [--force] [--json]
vetro delete <name|emoji|id> [--yes] [--json]
```

## Data Layout

Both `Vetro.app` and `vetro` resolve the runtime data directory in this order:

1. `VETRO_DATA_DIR` environment variable (explicit override)
2. `./.vetro/` when running from a source checkout (`<repo>/build/` or
   `<repo>/.build/`)
3. `~/.vetro/` for installed `Vetro.app` and `vetro` CLI binaries

```text
~/.vetro/                # mode 0700
├── vetro.sock           # mode 0600 (active while Vetro.app is running)
└── vms/
    └── <uuid>/          # mode 0700
        ├── config.json  # atomic write, mode 0600
        ├── disk.img     # sparse raw image (grows on demand), mode 0600
        └── nvram.bin    # per-VM EFI variable store, mode 0600
```

## Guest Tips (ARM64 Linux)

- **Booting an ISO**: Drag any ARM64 Linux `.iso` or `.img` onto the Manager
  window, pick it in **New Machine**, or pass `--iso` on the CLI. Vetro
  inspects ISO 9660 headers upfront and warns if an x86_64 or 32-bit x86 image
  is selected. After installation finishes, eject the ISO in Settings.
- **Mounting opt-in shared folders** (when enabled in VM Settings):
  ```bash
  sudo mkdir -p /mnt/vetro
  sudo mount -t virtiofs vetro /mnt/vetro
  ```
- **Native terminal shell (`vetro shell`)**: Connects over Virtio serial
  (`hvc0`), even on offline/isolated VMs (press `Enter` then `~.` or `Ctrl-]`
  to detach cleanly). On Ubuntu Desktop, enable the serial login prompt once
  inside the guest:
  ```bash
  sudo systemctl enable --now serial-getty@hvc0
  ```
- **Opt-in clipboard sharing** (when enabled in VM Settings): Requires
  `spice-vdagent` installed inside the guest.

## Scope & Honest Limitations

- **ARM64 Linux guests only**: No x86_64/Intel emulation, no Rosetta Linux
  translation, no Windows, and no macOS guests.
- **Apple Silicon + macOS 26 (Tahoe) only**: Built specifically for modern
  Apple Silicon Macs and macOS 26 APIs.
- **No disk snapshots yet**: In-memory pause/resume (including automatic
  pause/resume on host sleep/wake) works; persistent VM state snapshots are not
  implemented yet.
- **FreeBSD/arm64**: Requires FreeBSD 16-CURRENT (FreeBSD 15.1-RELEASE stalls
  upstream under Apple `Virtualization.framework`).
- **Ad-hoc signed**: Prebuilt releases are not notarized by Apple yet (see the
  Gatekeeper note above, or build from source with `make bundle`).

## Architecture & Development

`Vetro.app` is ~5 MB total (including the embedded `vetro` CLI, ~2 MB
compressed) and links only Apple system frameworks (`Virtualization`,
`SwiftUI`, `AppKit`, `Foundation`).

- `Sources/VetroCore/` — Models, ISO 9660 architecture inspector, security
  validator, sparse disk manager, private VM store,
  `VZVirtualMachineConfiguration` builder, observable runtime/manager, DHCP/ARP
  IP resolver, PTY serial console, same-user Unix-socket IPC, and CLI parser.
- `Sources/VetroApp/` — Native macOS SwiftUI + AppKit UI (`Optical Glass`
  Manager, `VZVirtualMachineView` Console windows, and Dock menu).
- `Sources/VetroCLI/` — `vetro` command-line interface.
- `Tests/VetroCoreTests/` — Unit tests covering secure defaults, ISO
  architecture detection, path/input validation, sparse disks, store
  permissions, IPC security/round-trips, CLI parsing, and VM configuration.
- `scripts/check.sh` — Runs `swift format lint --strict`, `swift build`
  (`-warnings-as-errors`), and `swift test`.
- `scripts/bundle.sh` — Builds, assembles (`AppIcon.icns` + embedded `vetro`),
  and ad-hoc signs `./build/Vetro.app` and `./build/vetro`.
- `scripts/release.sh` — Packages `build/release/Vetro-<version>-arm64.dmg`,
  `.zip`, and `SHA256SUMS.txt` using built-in macOS tools (`hdiutil`, `ditto`,
  `shasum`).
- `Casks/vetro.rb` — Homebrew Cask formula for `brew install --cask`.
- `Vetro.entitlements` — Minimal virtualization-only entitlement plist.

```bash
make check    # strict lint, build (-warnings-as-errors), and unit tests
make bundle   # release build -> ./build/Vetro.app + ./build/vetro
make release  # check + bundle + .dmg / .zip / SHA256SUMS.txt
make run      # debug build and launch ./build/Vetro.app
```

## License

Vetro is licensed under the [Apache License 2.0](LICENSE).
