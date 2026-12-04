import AppKit
import SwiftUI
import VetroCore
import Virtualization

/// Subclass of VZVirtualMachineView that reliably acquires keyboard & pointer
/// focus on appear and click without swallowing mouse events.
@MainActor
final class VetroVMView: VZVirtualMachineView {
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    focusIfPossible()
  }

  override func mouseDown(with event: NSEvent) {
    focusIfPossible()
    super.mouseDown(with: event)
  }

  func focusIfPossible() {
    guard let window, window.firstResponder !== self else { return }
    window.makeFirstResponder(self)
  }
}

/// Holds a weak reference to the active VM display view for scaling info and
/// on-demand thumbnail snapshots (invoked only on pause, stop, or close).
@MainActor
final class VMDisplayController {
  weak var vmView: VetroVMView?

  var backingScaleFactor: Double {
    let scale =
      vmView?.window?.backingScaleFactor
      ?? NSScreen.main?.backingScaleFactor
      ?? 2.0
    return max(1.0, Double(scale))
  }

  func focusDisplay() { vmView?.focusIfPossible() }

  /// Captures a scaled PNG thumbnail of the VM display view, if mounted and
  /// non-blank (skipping solid-black frames during early boot or uncomposited
  /// remote surfaces so cards keep their placeholder or last valid frame).
  func captureThumbnailPNG() -> Data? {
    guard let view = vmView,
      view.window != nil,
      view.bounds.width >= 32,
      view.bounds.height >= 32,
      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
    else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)

    let scale = min(1.0, 640.0 / max(1, view.bounds.width))
    let width = max(1, Int((view.bounds.width * scale).rounded()))
    let height = max(1, Int((view.bounds.height * scale).rounded()))
    guard let cgImage = rep.cgImage,
      let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
    else { return nil }

    ctx.interpolationQuality = .high
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

    guard let raw = ctx.data else { return nil }
    let bytes = UnsafeBufferPointer(
      start: raw.assumingMemoryBound(to: UInt8.self),
      count: width * height * 4
    )
    let hasVisiblePixel = stride(from: 0, to: bytes.count, by: 4).contains {
      bytes[$0] > 6 || bytes[$0 + 1] > 6 || bytes[$0 + 2] > 6
    }
    guard hasVisiblePixel, let scaled = ctx.makeImage() else { return nil }
    return NSBitmapImageRep(cgImage: scaled)
      .representation(using: .png, properties: [:])
  }
}

/// Native NSViewRepresentable hosting Apple's VZVirtualMachineView with
/// controlled 1.5x Retina / 1x non-Retina scaling.
struct VZDisplayView: NSViewRepresentable {
  let virtualMachine: VZVirtualMachine?
  let controller: VMDisplayController

  func makeNSView(context: Context) -> VetroVMView {
    let view = VetroVMView()
    view.capturesSystemKeys = true
    view.automaticallyReconfiguresDisplay = false
    view.virtualMachine = virtualMachine
    controller.vmView = view
    return view
  }

  func updateNSView(_ nsView: VetroVMView, context: Context) {
    if nsView.virtualMachine !== virtualMachine {
      nsView.virtualMachine = virtualMachine
    }
    controller.vmView = nsView
  }
}

/// Identifies a debounced display resize trigger.
private struct DisplayResizeKey: Equatable {
  let state: VMState
  let width: Int
  let height: Int
}

/// Grounded VM Console with non-overlapping titlebar and grouped right cluster.
struct VMConsoleView: View {
  let vm: VMRuntime
  let onBackToGallery: () -> Void
  let onOpenSettings: () -> Void
  let onError: (String) -> Void

  @State private var displayController = VMDisplayController()
  @State private var showPointerHint = true
  @State private var isFullScreen = false
  @State private var wasActiveInConsole = false
  @State private var isRestarting = false

  var body: some View {
    GeometryReader { proxy in
      let width = Int(proxy.size.width.rounded())
      let height = Int(proxy.size.height.rounded())

      ZStack {
        if let vzVM = vm.virtualMachine {
          VZDisplayView(virtualMachine: vzVM, controller: displayController)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          stoppedCanvasView
        }

        transientStatusOverlay

        if vm.isShutdownRequested {
          consoleToast(alignment: .bottom) {
            HStack(spacing: 6) {
              Image(systemName: "power")
                .font(.system(size: 11, weight: .semibold))
              Text("Shut down requested…")
            }
          }
        } else if showPointerHint && vm.state == .running {
          consoleToast(alignment: .bottomTrailing) {
            Text("Press ⌃⌥ to release pointer")
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(VetroTheme.consoleBackdrop)
      .task(id: DisplayResizeKey(state: vm.state, width: width, height: height))
      {
        guard vm.state == .running else { return }
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled, width > 0, height > 0 else { return }
        let multiplier = min(displayController.backingScaleFactor, 1.5)
        vm.reconfigureDisplay(
          width: Int((Double(width) * multiplier).rounded()),
          height: Int((Double(height) * multiplier).rounded())
        )
      }
    }
    .ignoresSafeArea(.all, edges: isFullScreen ? .top : [])
    .navigationTitle("\(vm.config.emoji) \(vm.config.name)")
    .navigationSubtitle(vm.state == .running ? "" : vm.state.displayName)
    .toolbarBackground(VetroTheme.canvasBackground, for: .windowToolbar)
    .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
    .toolbar { consoleToolbar }
    .task(id: vm.state) {
      guard vm.state == .running else { return }
      displayController.focusDisplay()
      showPointerHint = true
      try? await Task.sleep(for: .seconds(3.5))
      withAnimation(.easeOut(duration: 0.4)) { showPointerHint = false }
    }
    .onChange(of: vm.state) { _, newState in
      if newState.isActive {
        wasActiveInConsole = true
      } else if newState == .stopped && wasActiveInConsole && !isRestarting {
        onBackToGallery()
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(
        for: NSWindow.willEnterFullScreenNotification
      )
    ) { _ in isFullScreen = true }
    .onReceive(
      NotificationCenter.default.publisher(
        for: NSWindow.didExitFullScreenNotification
      )
    ) { _ in isFullScreen = false }
    .onAppear {
      if vm.state.isActive { wasActiveInConsole = true }
      let window = displayController.vmView?.window ?? NSApp.keyWindow
      isFullScreen = window?.styleMask.contains(.fullScreen) ?? false
      displayController.focusDisplay()
    }
    .onDisappear { captureAndSaveThumbnail() }
  }

  // MARK: - Overlays

  private var stoppedCanvasView: some View {
    VStack(spacing: 16) {
      Text(vm.config.emoji).font(.system(size: 54))
      Text(vm.config.name)
        .font(.title2.weight(.semibold))
        .foregroundStyle(.white)

      if vm.state == .error, let err = vm.lastError {
        Text(err)
          .font(.callout)
          .foregroundStyle(.red.opacity(0.9))
          .multilineTextAlignment(.center)
          .frame(maxWidth: 420)
      } else {
        Text("This virtual machine is stopped.")
          .font(.callout)
          .foregroundStyle(.white.opacity(0.65))
      }

      HStack(spacing: 12) {
        Button("Start Machine", systemImage: "play.fill") {
          runAction(when: [.stopped, .error]) { try await vm.start() }
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)

        Button("Back to Gallery", action: onBackToGallery)
          .buttonStyle(.bordered)
          .buttonBorderShape(.capsule)
          .controlSize(.large)
      }
    }
    .padding(32)
    .environment(\.colorScheme, .dark)
  }

  @ViewBuilder
  private var transientStatusOverlay: some View {
    if let message = overlayMessage {
      VStack(spacing: 12) {
        if vm.state.isTransitioning {
          ProgressView().controlSize(.regular).tint(.white)
        } else {
          Image(systemName: "pause.circle.fill")
            .font(.system(size: 32))
            .foregroundStyle(.orange)
        }
        Text(message).font(.headline).foregroundStyle(.white)
      }
      .padding(.horizontal, 28)
      .padding(.vertical, 22)
      .background(
        .ultraThinMaterial,
        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
      )
      .allowsHitTesting(false)
    }
  }

  private var overlayMessage: String? {
    switch vm.state {
    case .starting: return "Starting \(vm.config.name)…"
    case .pausing: return "Pausing \(vm.config.name)…"
    case .paused: return "\(vm.config.name) is Paused"
    case .resuming: return "Resuming \(vm.config.name)…"
    case .stopped, .running, .stopping, .error: return nil
    }
  }

  private func consoleToast<Content: View>(
    alignment: Alignment,
    @ViewBuilder content: () -> Content
  ) -> some View {
    content()
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(.white.opacity(0.92))
      .padding(.horizontal, 13)
      .padding(.vertical, 7)
      .background(.ultraThinMaterial, in: Capsule())
      .background(Color.black.opacity(0.45), in: Capsule())
      .overlay(
        Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
      )
      .padding(16)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
      .allowsHitTesting(false)
      .transition(.opacity)
  }

  // MARK: - Toolbar

  @ToolbarContentBuilder
  private var consoleToolbar: some ToolbarContent {
    ToolbarItem(placement: .navigation) {
      Button("Gallery", systemImage: "chevron.left") {
        captureAndSaveThumbnail()
        onBackToGallery()
      }
      .help("Show Gallery (machine stays running)")
    }

    ToolbarItemGroup(placement: .primaryAction) {
      if vm.state == .paused {
        Button("Resume", systemImage: "play.fill") {
          runAction(when: [.paused]) {
            try await vm.resume()
            displayController.focusDisplay()
          }
        }
        .help("Resume virtual machine")
      } else if vm.state == .running {
        Button("Pause", systemImage: "pause.fill") {
          runAction(when: [.running], captureThumbnail: true) {
            try await vm.pause()
          }
        }
        .help("Pause virtual machine")
      } else {
        Button("Start", systemImage: "play.fill") {
          runAction(when: [.stopped, .error]) { try await vm.start() }
        }
        .disabled(vm.state.isTransitioning)
        .help("Start virtual machine")
      }

      Menu("Power", systemImage: "power") {
        Button("Shut Down", systemImage: "power") {
          captureAndSaveThumbnail()
          do {
            try vm.requestStop()
          } catch {
            onError(error.localizedDescription)
          }
        }
        .disabled(vm.state != .running)

        Button("Restart", systemImage: "arrow.clockwise") {
          runAction(when: [.running, .paused], captureThumbnail: true) {
            isRestarting = true
            defer { isRestarting = false }
            try await vm.restart()
          }
        }
        .disabled(vm.state != .running && vm.state != .paused)

        Divider()

        Button("Force Stop", systemImage: "stop.circle", role: .destructive) {
          runAction(captureThumbnail: true) { try await vm.forceStop() }
        }
        .disabled(!vm.state.isActive)
      }
      .help("Shut down, restart, or force stop")

      Button("Settings", systemImage: "gearshape", action: onOpenSettings)
        .help("Machine Settings (⌘,)")
    }
  }

  // MARK: - Actions

  private func captureAndSaveThumbnail() {
    guard vm.state == .running || vm.state == .paused else { return }
    if let png = displayController.captureThumbnailPNG() {
      vm.saveThumbnail(png)
    }
  }

  private func runAction(
    when allowedStates: Set<VMState>? = nil,
    captureThumbnail: Bool = false,
    _ operation: @escaping @MainActor () async throws -> Void
  ) {
    let isAllowed = { allowedStates?.contains(vm.state) ?? vm.state.isActive }
    guard isAllowed() else { return }
    if captureThumbnail { captureAndSaveThumbnail() }
    Task { @MainActor in
      guard isAllowed() else { return }
      do {
        try await operation()
      } catch {
        onError(error.localizedDescription)
      }
    }
  }
}
