# Vetro — Agent & Contributor Guide

## Architecture & Zero-Dependency Rule
- Pure Swift targeting macOS 26+ (Tahoe) on Apple Silicon (`arm64`), using only
  Apple system frameworks (`Virtualization`, `SwiftUI`, `AppKit`, `Foundation`).
- Zero external SwiftPM packages and zero third-party tools or binaries.
- Targets: `VetroCore` (virtualization, storage, security validation, ISO
  inspection, DHCP resolver, PTY serial console, Unix-socket IPC, CLI parser),
  `VetroApp` (macOS GUI), `VetroCLI` (`vetro` CLI), and `VetroCoreTests`.

## Build, Lint & Signing
- Always verify changes with `make check` (`./scripts/check.sh`): runs Google
  Swift Style (80-char max line length, 2-space indent) via
  `swift format lint --strict`, `swift build`, and `swift test` (auto-detecting
  CommandLineTools-only SDK and `TestingMacros` plugin paths when Xcode is not
  installed).
- Build distributable signed artifacts with `make bundle`
  (`./scripts/bundle.sh --release`): compiles `Resources/AppIcon.png` into
  `AppIcon.icns` via built-in `sips` + `iconutil`, bundles `vetro` inside
  `build/Vetro.app/Contents/Helpers/vetro` (and sibling `build/vetro`), and
  ad-hoc signs inside-out with `Vetro.entitlements`.
- Package GitHub Release artifacts (`Vetro-<version>-arm64.dmg`, `.zip`,
  `SHA256SUMS.txt`) with `make release` (`./scripts/release.sh`).
- Keep the build warning-free (`-Xswiftc -warnings-as-errors`, enforced by
  `scripts/check.sh`).

## Security & Isolation Invariants
- Secure-by-default posture: clipboard sharing OFF, shared folders OFF (and
  read-only by default), microphone input OFF, audio output ON, network NAT
  (with explicit offline/isolated mode).
- Never attach VirtioFS (`directorySharingDevices`) when no shared folders are
  configured, and never attach Spice (`consoleDevices`) when clipboard sharing
  is disabled.
- Enforce `0700` on VM directories and `0600` on configs, sparse disks, NVRAM,
  slave PTYs (`FD_CLOEXEC`), and `.vetro/vetro.sock` (mutual `getpeereid`
  same-UID check and 64 KiB payload cap).
- Keep `Vetro.entitlements` minimal: `com.apple.security.virtualization` only.

## Runtime Data
- Data directory resolution: `VETRO_DATA_DIR` override -> `./.vetro/` when
  running from a source checkout (`<repo>/build/` or `<repo>/.build/`) ->
  `~/.vetro/` for installed `Vetro.app` and `vetro` CLI binaries; do not write
  to `~/Library/Application Support/Vetro`.
- Never commit `.vetro/`, `.build/`, `build/`, `*.app`, `*.dmg`, `*.iso`, or
  `*.img`.

## Product & UI Ethos
- Keep code lean, readable, and dependency-free.
- Follow `docs/DESIGN_SYSTEM.md` ("Optical Glass").
- Compact Manager Window (`Window`, Style A borderless inset-hover rows) +
  dedicated per-VM Console Windows (`WindowGroup(for: UUID.self)`,
  `NSWindow.allowsAutomaticWindowTabbing = false`, auto-hiding Full Screen
  toolbar) + native Dock right-click menu (`applicationDockMenu`, zero menu bar
  icon, keeping running VMs alive when windows close).
- Zero technical jargon or redundant chrome: if an element is painted on
  screen, it must earn its keep.
