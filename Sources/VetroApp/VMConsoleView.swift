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

/// Holds weak references to the active VM display view and host NSWindow for
/// scaling info, focus, and Full Screen tracking even when the VM is stopped.
@MainActor
final class VMDisplayController {
  weak var vmView: VetroVMView?
  weak var hostWindow: NSWindow?

  var backingScaleFactor: Double {
    let scale =
      vmView?.window?.backingScaleFactor
      ?? hostWindow?.backingScaleFactor
      ?? NSScreen.main?.backingScaleFactor
      ?? 2.0
    return max(1.0, Double(scale))
  }

  func focusDisplay() { vmView?.focusIfPossible() }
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

/// Dedicated distraction-free VM Console window (grounded titlebar with plain
/// identity left, empty drag center, and grouped `[⏸ | ⏻▾ | ⚙]` right cluster).
struct VMConsoleView: View {
  let vm: VMRuntime
  let displayController: VMDisplayController
  let onCloseConsole: () -> Void
  let onOpenSettings: () -> Void
  let onError: (String) -> Void

  @State private var showInputHint = true
  @State private var isFullScreen = false
  @State private var wasActiveInConsole = false
  @State private var isRestarting = false

  private var trackedWindow: NSWindow? {
    displayController.hostWindow ?? displayController.vmView?.window
  }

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
        } else if showInputHint && vm.state == .running {
          consoleToast(alignment: .bottomTrailing) {
            Text("Press ⌃⌥ to release input")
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
      showInputHint = true
      try? await Task.sleep(for: .seconds(3.5))
      guard !Task.isCancelled else { return }
      withAnimation(.easeOut(duration: 0.4)) { showInputHint = false }
    }
    .onChange(of: vm.state) { _, newState in
      if newState.isActive {
        wasActiveInConsole = true
      } else if newState == .stopped && wasActiveInConsole && !isRestarting {
        onCloseConsole()
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(
        for: NSWindow.willEnterFullScreenNotification
      )
    ) { notification in
      if let win = trackedWindow, notification.object as? NSWindow === win {
        isFullScreen = true
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(
        for: NSWindow.didExitFullScreenNotification
      )
    ) { notification in
      if let win = trackedWindow, notification.object as? NSWindow === win {
        isFullScreen = false
      }
    }
    .onAppear {
      if vm.state.isActive { wasActiveInConsole = true }
      let window = trackedWindow ?? NSApp.keyWindow
      isFullScreen = window?.styleMask.contains(.fullScreen) ?? false
      displayController.focusDisplay()
    }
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

        Button("Close Window", action: onCloseConsole)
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
          runAction(when: [.running]) { try await vm.pause() }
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
          do {
            try vm.requestStop()
          } catch {
            onError(error.localizedDescription)
          }
        }
        .disabled(vm.state != .running)

        Button("Restart", systemImage: "arrow.clockwise") {
          runAction(when: [.running, .paused]) {
            isRestarting = true
            defer { isRestarting = false }
            try await vm.restart()
          }
        }
        .disabled(vm.state != .running && vm.state != .paused)

        Divider()

        Button("Force Stop", systemImage: "stop.circle", role: .destructive) {
          runAction { try await vm.forceStop() }
        }
        .disabled(!vm.state.isActive)
      }
      .help("Shut down, restart, or force stop")

      Button("Settings", systemImage: "gearshape", action: onOpenSettings)
        .help("Machine Settings (⌘,)")
    }
  }

  // MARK: - Actions

  private func runAction(
    when allowedStates: Set<VMState>? = nil,
    _ operation: @escaping @MainActor () async throws -> Void
  ) {
    let isAllowed = { allowedStates?.contains(vm.state) ?? vm.state.isActive }
    guard isAllowed() else { return }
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
