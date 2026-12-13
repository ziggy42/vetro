import AppKit
import SwiftUI
import VetroCore

/// Renders Vetro's crisp 18×18 pt monochrome template Sliding Panes icon for
/// the macOS menu bar, adding a subtle status dot with knockout halo when any
/// virtual machine is active.
enum MenuBarIconRenderer {
  @MainActor
  static func icon(hasActiveVM: Bool) -> NSImage {
    let size = NSSize(width: 18, height: 18)
    let image = NSImage(size: size, flipped: false) { _ in
      guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
      let rear = NSBezierPath(
        roundedRect: NSRect(x: 2.0, y: 8.5, width: 10.0, height: 6.5),
        xRadius: 2.0,
        yRadius: 2.0
      )
      let frontRect = NSRect(x: 6.0, y: 3.5, width: 10.0, height: 6.5)
      let front = NSBezierPath(
        roundedRect: frontRect, xRadius: 2.0, yRadius: 2.0)

      NSColor.black.setStroke()
      rear.lineWidth = 1.4
      rear.stroke()

      // Clear front pane interior so rear outline cleanly tucks behind it.
      ctx.saveGState()
      ctx.setBlendMode(.clear)
      front.fill()
      ctx.restoreGState()

      front.lineWidth = 1.4
      front.stroke()

      if hasActiveVM {
        let dotDiameter: CGFloat = 3.5
        let haloDiameter = dotDiameter + 2.0
        let center = NSPoint(x: 15.0, y: 3.2)

        ctx.saveGState()
        ctx.setBlendMode(.clear)
        let halo = NSBezierPath(
          ovalIn: NSRect(
            x: center.x - haloDiameter / 2,
            y: center.y - haloDiameter / 2,
            width: haloDiameter,
            height: haloDiameter
          )
        )
        halo.fill()
        ctx.restoreGState()

        NSColor.black.setFill()
        let dot = NSBezierPath(
          ovalIn: NSRect(
            x: center.x - dotDiameter / 2,
            y: center.y - dotDiameter / 2,
            width: dotDiameter,
            height: dotDiameter
          )
        )
        dot.fill()
      }
      return true
    }
    image.isTemplate = true
    return image
  }
}

/// Always-mounted Menu Bar label that keeps a live `openWindow` hook registered
/// on WorkspaceCoordinator so Dock reopen and 0-window commands always work.
struct VetroMenuBarLabel: View {
  let coordinator: WorkspaceCoordinator
  @Environment(\.openWindow) private var openWindow
  @State private var didEnsureLaunchWindow = false

  var body: some View {
    Image(
      nsImage: MenuBarIconRenderer.icon(hasActiveVM: coordinator.hasActiveVM)
    )
    .accessibilityLabel("Vetro")
    .onAppear {
      coordinator.onRevealMainWindow = { openWindow(id: "main") }
      guard !didEnsureLaunchWindow else { return }
      didEnsureLaunchWindow = true
      DispatchQueue.main.async {
        let hasVisibleMain = NSApplication.shared.windows.contains {
          $0.isVisible && $0.canBecomeMain
        }
        if !coordinator.isManagerAttached && !hasVisibleMain {
          coordinator.revealMainWindow()
        }
      }
    }
  }
}

/// Native macOS Menu Bar menu mirroring the exact canonical VM quick actions
/// from the Manager `⋯` menu so both surfaces stay 100% consistent.
struct VetroMenuBarContent: View {
  let manager: VMManager
  let coordinator: WorkspaceCoordinator
  @Environment(\.openWindow) private var openWindow

  private var activeVMs: [VMRuntime] {
    manager.vms.filter { $0.state.isActive }
  }

  private var stoppedVMs: [VMRuntime] {
    manager.vms.filter { !$0.state.isActive }
  }

  private var activeSectionTitle: String {
    if activeVMs.allSatisfy({ $0.state == .running }) {
      return "Running"
    }
    if activeVMs.allSatisfy({ $0.state == .paused }) {
      return "Paused"
    }
    return "Active"
  }

  var body: some View {
    if manager.vms.isEmpty {
      Text("No machines yet")
    } else {
      if !activeVMs.isEmpty {
        Section(activeSectionTitle) {
          ForEach(activeVMs) { vm in
            vmSubmenu(for: vm)
          }
        }
      }
      if !stoppedVMs.isEmpty {
        Section("Stopped") {
          ForEach(stoppedVMs) { vm in
            vmSubmenu(for: vm)
          }
        }
      }
    }

    Divider()

    Button("Show Vetro") { revealManagerWindow() }
    Button("New Machine…") {
      coordinator.requestManagerPresentation(.newMachine()) {
        revealManagerWindow()
      }
    }

    Divider()

    Button("Quit Vetro") { NSApplication.shared.terminate(nil) }
      .keyboardShortcut("q", modifiers: .command)
  }

  private func vmSubmenu(for vm: VMRuntime) -> some View {
    Menu("\(vm.config.emoji) \(vm.config.name)") {
      VMQuickActionsMenuContent(vm: vm, includePrimaryAction: true) {
        target, action in
        coordinator.handleAction(
          target,
          action,
          openConsole: { id in
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(value: id)
          },
          revealManager: { revealManagerWindow() }
        )
      }
    }
  }

  private func revealManagerWindow() {
    coordinator.onRevealMainWindow = { openWindow(id: "main") }
    NSApplication.shared.activate(ignoringOtherApps: true)
    openWindow(id: "main")
  }
}
