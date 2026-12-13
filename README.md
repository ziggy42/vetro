# Vetro

A lightweight macOS app and CLI for running ARM64 Linux virtual machines on
Apple Silicon using Apple's `Virtualization.framework`.

Built in pure Swift (`SwiftUI`, `AppKit`, `Virtualization`) with zero
third-party dependencies (~5 MB app bundle, ~2 MB download). Requires an Apple
Silicon Mac (`arm64`) running macOS 26 (Tahoe) or later and ARM64 Linux guest
images.

![Vetro Manager window in Light and Dark mode](docs/images/hero.png)

## Highlights

- **Zero dependencies**: Pure Swift on top of `Virtualization.framework` — no
  Electron, no QEMU, no background daemons, and no external SwiftPM packages.
- **Minimal host exposure**: New machines start with clipboard sharing off,
  shared folders off, microphone off, and an optional offline mode that omits
  the virtual NIC.
- **Native macOS interface**: Compact manager window with drag-and-drop
  `.iso`/`.img` creation, dedicated per-VM console windows with Full Screen
  support, and a Dock right-click menu that keeps running machines alive when
  windows close.
- **Bundled CLI**: Scriptable `vetro` CLI with `--json` output, standalone
  headless execution (`vetro run`), and a serial terminal (`vetro shell` over
  `hvc0`) that works even on offline VMs.

![ARM64 Ubuntu Desktop running in a Vetro Console window](docs/images/console.png)

## Requirements

- Apple Silicon Mac (`arm64`)
- macOS 26 (Tahoe) or later
- ARM64 Linux installer image (`.iso` or `.img` — tested with Ubuntu, Debian,
  Fedora, and Alpine)

## Download & Install

### Option 1: Homebrew (Recommended)

Installs `Vetro.app` into `/Applications` and links `vetro` onto your `PATH`:

```bash
brew tap ziggy42/vetro https://github.com/ziggy42/vetro
brew install --cask ziggy42/vetro/vetro
xattr -dr com.apple.quarantine /Applications/Vetro.app
```

Verify the CLI:

```bash
vetro --version
```

Upgrade later:

```bash
brew upgrade --cask vetro
xattr -dr com.apple.quarantine /Applications/Vetro.app
```

Uninstall completely (removes `Vetro.app`, `vetro` CLI, `~/.vetro/`, and
preferences):

```bash
brew uninstall --cask --zap vetro
```

> **Gatekeeper note:** Vetro is ad-hoc signed and not notarized with a paid
> Apple Developer ID, so macOS may warn that it cannot be verified on
> downloaded builds. Clear the quarantine attribute once with
> `xattr -dr com.apple.quarantine /Applications/Vetro.app`, allow it via
> **System Settings → Privacy & Security → Open Anyway**, or build from source
> below.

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
ln -sf /Applications/Vetro.app/Contents/Helpers/vetro /opt/homebrew/bin/vetro
vetro --version
```

*(If you don't use Homebrew, symlink into `~/.local/bin/vetro` or
`/usr/local/bin/vetro`.)*

### Option 3: Build from Source

Requires Xcode or Apple Command Line Tools (`xcode-select --install`):

```bash
git clone https://github.com/ziggy42/vetro.git && cd vetro && make bundle
```

This builds and locally signs `./build/Vetro.app` (with `vetro` embedded) and
`./build/vetro` with no quarantine attribute. Copy `./build/Vetro.app` to
`/Applications` or launch it directly with `open ./build/Vetro.app`.

## Defaults

| Capability | Default | Notes |
| --- | --- | --- |
| Clipboard sharing | Off | Opt-in per VM. No Spice agent device is attached unless enabled. |
| Shared folders | Off | Opt-in per VM, read-only by default. VirtioFS is not attached when empty. Paths are canonicalized and validated against symlinks, traversal, and sensitive host paths (`/`, `/System`, `~`, `~/.ssh`, `Library`, `~/.vetro`, etc.). |
| Microphone input | Off | Opt-in per VM. Audio output is on by default. |
| Network | NAT | Isolated mode omits the virtual NIC completely. |
| Storage | `~/.vetro/` (`0700`) | VM configs, sparse disks, EFI NVRAM, and the `0600` IPC socket stay inside a private `0700` directory. |
| Local IPC | Same-user socket (`0600`) | `vetro` CLI talks to `Vetro.app` via `vetro.sock` with mutual `getpeereid` UID verification and a 64 KiB payload cap. |
| Entitlements | Minimal | Signed with `Vetro.entitlements` containing only `com.apple.security.virtualization`. |

## CLI Usage

The `vetro` CLI works interactively and with `--json` for scripts and
automation. When `Vetro.app` is running, lifecycle commands control live GUI
machines over `~/.vetro/vetro.sock`; `vetro run` runs a machine headless
directly in your terminal over serial, and `vetro stop` stops machines started
in either `Vetro.app` or `vetro run`.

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
vetro start <name|emoji|id> [--json]   # start in Vetro.app (launches Vetro.app if needed)
vetro run <name|emoji|id>              # run headless in this terminal (serial; ~. or Ctrl-] to stop)
vetro shell <name|emoji|id>            # attach terminal to running VM's hvc0 console (~. or Ctrl-] to detach)
vetro pause <name|emoji|id> [--json]
vetro resume <name|emoji|id> [--json]
vetro stop <name|emoji|id> [--force] [--json]
vetro delete <name|emoji|id> [--yes] [--json]
```

## Data Layout

Both `Vetro.app` and `vetro` store VM data in `~/.vetro/` (overridable via the
`VETRO_DATA_DIR` environment variable):

```text
~/.vetro/                # mode 0700
├── vetro.sock           # mode 0600 (active while Vetro.app is running)
└── vms/
    └── <uuid>/          # mode 0700
        ├── config.json  # atomic write, mode 0600
        ├── disk.img     # sparse raw image (grows on demand), mode 0600
        └── nvram.bin    # per-VM EFI variable store, mode 0600
```

## Guest Guide

See the [Guest Guide](docs/README.md) for serial console tips, clipboard
sharing, shared folders, and installer ISO handling.

## Scope & Limitations

- **ARM64 Linux guests only**: No x86_64/Intel emulation, no Rosetta Linux
  translation, no Windows, and no macOS guests.
- **Apple Silicon + macOS 26 (Tahoe) only**: Built for Apple Silicon Macs and
  macOS 26 APIs.
- **No disk snapshots**: In-memory pause/resume works; persistent VM state
  snapshots are not implemented.
- **FreeBSD/arm64**: Requires FreeBSD 16-CURRENT (FreeBSD 15.1-RELEASE stalls
  upstream under Apple `Virtualization.framework`).
- **Ad-hoc signed**: Prebuilt releases are not notarized by Apple (see the
  Gatekeeper note above, or build from source with `make bundle`).

## Development

```bash
make check    # strict lint, build (-warnings-as-errors), and unit tests
make bundle   # release build -> ./build/Vetro.app + ./build/vetro
make release  # check + bundle + .dmg / .zip / SHA256SUMS.txt
make run      # debug build and launch ./build/Vetro.app
```

See [AGENTS.md](AGENTS.md) for project structure, build details, and security
invariants.

## License

Vetro is licensed under the [Apache License 2.0](LICENSE).
