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

/// Native NSViewRepresentable hosting Apple's VZVirtualMachineView with
/// controlled 1.5x Retina / 1x non-Retina scaling.
struct VZDisplayView: NSViewRepresentable {
  let virtualMachine: VZVirtualMachine?
  let isRunning: Bool

  final class Coordinator {
    var wasRunning = false
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> VetroVMView {
    let view = VetroVMView()
    view.capturesSystemKeys = true
    view.automaticallyReconfiguresDisplay = false
    view.autoresizingMask = [.width, .height]
    view.clipsToBounds = true
    view.virtualMachine = virtualMachine
    context.coordinator.wasRunning = isRunning
    return view
  }

  func updateNSView(_ nsView: VetroVMView, context: Context) {
    if nsView.virtualMachine !== virtualMachine {
      nsView.virtualMachine = virtualMachine
    }
    if isRunning && !context.coordinator.wasRunning {
      nsView.focusIfPossible()
    }
    context.coordinator.wasRunning = isRunning
  }
}

/// Captures display dimensions and scale for baseline/delta tracking.
private struct DisplayMetrics: Equatable {
  let width: Int
  let height: Int
  let scale: Double
}

/// Identifies a debounced display resize trigger (including display scale and
/// Full Screen transition gating).
private struct DisplayResizeKey: Equatable {
  let state: VMState
  let metrics: DisplayMetrics
  let isTransitioningFullScreen: Bool
}

/// Dedicated distraction-free VM Console window (grounded titlebar with plain
/// identity left, empty drag center, and grouped `[⏻▾ | ⚙]` right cluster).
struct VMConsoleView: View {
  let vm: VMRuntime
  let isFullScreen: Bool
  let isTransitioningFullScreen: Bool
  let onCloseConsole: () -> Void
  let onOpenSettings: () -> Void
  let onError: (String) -> Void

  @Environment(\.displayScale) private var displayScale
  @State private var displaySize: CGSize = .zero
  @State private var lastDisplayMetrics: DisplayMetrics?
  @State private var showInputHint = true
  @State private var wasActiveInConsole = false
  @State private var isRestarting = false

  private var resizeKey: DisplayResizeKey {
    DisplayResizeKey(
      state: vm.state,
      metrics: DisplayMetrics(
        width: Int(displaySize.width.rounded()),
        height: Int(displaySize.height.rounded()),
        scale: max(1.0, Double(displayScale))
      ),
      isTransitioningFullScreen: isTransitioningFullScreen
    )
  }

  var body: some View {
    ZStack {
      if let vzVM = vm.virtualMachine {
        VZDisplayView(virtualMachine: vzVM, isRunning: vm.state == .running)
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
    .onGeometryChange(for: CGSize.self) {
      $0.size
    } action: {
      displaySize = $0
    }
    .task(id: resizeKey) {
      let key = resizeKey
      guard key.state == .running,
        !key.isTransitioningFullScreen,
        key.metrics.width > 0,
        key.metrics.height > 0
      else {
        return
      }
      try? await Task.sleep(for: .milliseconds(200))
      guard !Task.isCancelled else { return }
      // Skip the initial settled launch size (so Linux virtio-gpu fbcon boots
      // at clean 16:10 1680x1050) and deduplicate unchanged resizes across
      // Pause/Resume, sleep/wake, or canceled Full Screen transitions.
      if lastDisplayMetrics == nil || lastDisplayMetrics == key.metrics {
        lastDisplayMetrics = key.metrics
        return
      }
      lastDisplayMetrics = key.metrics
      let multiplier = min(key.metrics.scale, 1.5)
      vm.reconfigureDisplay(
        width: Int((Double(key.metrics.width) * multiplier).rounded()),
        height: Int((Double(key.metrics.height) * multiplier).rounded())
      )
    }
    .ignoresSafeArea(.all, edges: isFullScreen ? .top : [])
    .navigationTitle("\(vm.config.emoji) \(vm.config.name)")
    .navigationSubtitle(navigationSubtitle)
    .toolbarBackground(VetroTheme.canvasBackground, for: .windowToolbar)
    .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
    .toolbar { consoleToolbar }
    .task(id: vm.state) {
      guard vm.state == .running else { return }
      showInputHint = true
      try? await Task.sleep(for: .seconds(3.5))
      guard !Task.isCancelled else { return }
      withAnimation(.easeOut(duration: 0.4)) { showInputHint = false }
    }
    .onChange(of: vm.state, initial: true) { _, newState in
      if newState.isActive {
        wasActiveInConsole = true
      } else {
        lastDisplayMetrics = nil
        if newState == .stopped && wasActiveInConsole && !isRestarting {
          onCloseConsole()
        }
      }
    }
  }

  // MARK: - Overlays

  private var stoppedCanvasView: some View {
    let squircle = RoundedRectangle(cornerRadius: 16, style: .continuous)

    return VStack(spacing: 16) {
      Text(vm.config.emoji)
        .font(.system(size: 34))
        .frame(width: 64, height: 64)
        .background(VetroTheme.rgb(0.133, 0.149, 0.188), in: squircle)
        .overlay(
          squircle.strokeBorder(
            LinearGradient(
              colors: [Color.white.opacity(0.20), Color.white.opacity(0.06)],
              startPoint: .top,
              endPoint: .bottom
            ),
            lineWidth: 0.75
          )
        )
        .shadow(color: .black.opacity(0.38), radius: 10, y: 4)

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
      let cardShape = RoundedRectangle(cornerRadius: 18, style: .continuous)
      VStack(spacing: 12) {
        if vm.state.isTransitioning {
          ProgressView().controlSize(.regular).tint(.white)
        } else {
          Image(systemName: "pause.circle.fill")
            .font(.system(size: 32))
            .foregroundStyle(.orange)
        }
        Text(message).font(.headline).foregroundStyle(.white)

        if vm.state == .paused {
          Button(
            "Resume", systemImage: "play.fill", action: resumePausedMachine
          )
          .buttonStyle(.borderedProminent)
          .buttonBorderShape(.capsule)
          .controlSize(.large)
          .padding(.top, 2)
        }
      }
      .padding(.horizontal, 28)
      .padding(.vertical, 22)
      .background {
        ZStack {
          cardShape.fill(.ultraThinMaterial)
          cardShape.fill(Color.black.opacity(0.35))
        }
      }
      .overlay(
        cardShape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
      )
      .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
      .environment(\.colorScheme, .dark)
      .allowsHitTesting(vm.state == .paused)
    }
  }

  private var navigationSubtitle: String {
    switch vm.state {
    case .paused, .starting, .pausing, .resuming, .stopping:
      return vm.state.displayName
    case .running, .stopped, .error:
      return ""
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

  private func resumePausedMachine() {
    runAction(when: [.paused]) {
      try await vm.resume()
    }
  }

  private func restartMachine() {
    runAction(when: [.running, .paused]) {
      isRestarting = true
      defer { isRestarting = false }
      try await vm.restart()
    }
  }

  @ToolbarContentBuilder
  private var consoleToolbar: some ToolbarContent {
    ToolbarItemGroup(placement: .primaryAction) {
      Menu("Power", systemImage: "power") {
        if vm.state == .running {
          Button("Pause", systemImage: "pause.fill") {
            runAction(when: [.running]) { try await vm.pause() }
          }
          Button("Restart", systemImage: "arrow.clockwise") {
            restartMachine()
          }
          Button("Shut Down", systemImage: "power") {
            do {
              try vm.requestStop()
            } catch {
              onError(error.localizedDescription)
            }
          }

          Divider()

          Button("Force Stop", systemImage: "stop.circle", role: .destructive) {
            runAction { try await vm.forceStop() }
          }
        } else if vm.state == .paused {
          Button(
            "Resume", systemImage: "play.fill", action: resumePausedMachine
          )
          Button("Restart", systemImage: "arrow.clockwise") {
            restartMachine()
          }

          Divider()

          Button("Force Stop", systemImage: "stop.circle", role: .destructive) {
            runAction { try await vm.forceStop() }
          }
        } else if vm.state.isTransitioning {
          Button("Force Stop", systemImage: "stop.circle", role: .destructive) {
            runAction { try await vm.forceStop() }
          }
        } else {
          Button("Start", systemImage: "play.fill") {
            runAction(when: [.stopped, .error]) { try await vm.start() }
          }
        }
      }
      .help("Machine power actions")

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
