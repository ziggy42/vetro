# Vetro — Agent & Contributor Guide

## Architecture & Zero-Dependency Rule
- Pure Swift targeting macOS 26+ (Tahoe) on Apple Silicon (`arm64`), using only
  Apple system frameworks (`Virtualization`, `SwiftUI`, `AppKit`, `Foundation`,
  `AVFoundation`).
- Zero external SwiftPM packages and zero third-party tools or binaries.
- Targets: `VetroCore` (virtualization, storage, security validation, ISO
  inspection, DHCP/ARP resolver, PTY serial console, Unix-socket IPC),
  `VetroApp` (macOS GUI), `VetroCLI` (`vetro` CLI & argument parser), and
  `VetroCoreTests`.

## Build, Lint & Signing
- Shared SDK and `TestingMacros` plugin detection lives in `scripts/swift-env.sh`
  (sourced by `scripts/check.sh`, `scripts/bundle.sh`, and `Makefile`).
- Always verify changes with `make check` (`./scripts/check.sh`): runs Google
  Swift Style (80-char max line length, 2-space indent) via
  `swift format lint --strict`, `swift build` (`-Xswiftc -warnings-as-errors`),
  and `swift test`.
- Build distributable signed artifacts with `make bundle`
  (`./scripts/bundle.sh --release`, without `-warnings-as-errors` so newer
  toolchains never break user source builds): compiles `Resources/AppIcon.png`
  into `AppIcon.icns` via built-in `sips` + `iconutil`, bundles `vetro` inside
  `build/Vetro.app/Contents/Helpers/vetro` (and sibling `build/vetro`), and
  ad-hoc signs inside-out, giving `Vetro.entitlements` to `Vetro.app` only
  (the CLI never runs a machine).
- Package GitHub Release artifacts (`Vetro-<version>-arm64.dmg`, `.zip`,
  `SHA256SUMS.txt`) with `make release` (`./scripts/release.sh`).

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
- Data directory resolution: `VETRO_DATA_DIR` override -> `~/.vetro/`; do not
  write to `~/Library/Application Support/Vetro`.
- Never commit `.vetro/`, `.build/`, `build/`, `*.app`, `*.dmg`, `*.iso`, or
  `*.img`.

## Product & UI Ethos
- Keep code lean, readable, and dependency-free.
- Follow `docs/DESIGN_SYSTEM.md`.
- Compact manager window (`Window`, borderless hover rows) + dedicated per-VM
  console windows (`WindowGroup(for: UUID.self)`,
  `NSWindow.allowsAutomaticWindowTabbing = false`, auto-hiding Full Screen
  toolbar) + native Dock right-click menu (`applicationDockMenu`, no menu bar
  icon, keeping running VMs alive when windows close).
- Zero technical jargon or redundant chrome: if an element is painted on
  screen, it must earn its keep.
