import SwiftUI
import VetroCore

/// Accent-blue capsule toolbar button that preserves color inside NSToolbar.
private struct NewMachineToolbarButton: View {
  let action: () -> Void
  @State private var isHovered = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Image(systemName: "plus")
          .font(.system(size: 12, weight: .semibold))
        Text("New Machine")
          .font(.system(size: 13, weight: .medium))
      }
      .foregroundStyle(.white)
      .padding(.horizontal, 12)
      .padding(.vertical, 5)
      .background(
        Capsule()
          .fill(Color.accentColor)
          .overlay(Capsule().fill(Color.white.opacity(isHovered ? 0.14 : 0.0)))
      )
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .onHover { isHovered = $0 }
    .help("Create a new virtual machine (⌘N)")
  }
}

/// Sculpted 22×22 pt monochrome Optical Glass keycap for the empty-state hint.
private struct OpticalKeycap: View {
  let symbol: String
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let isDark = colorScheme == .dark
    let shape = RoundedRectangle(cornerRadius: 5.5, style: .continuous)
    let surface = isDark ? VetroTheme.rgb(0.145, 0.161, 0.196) : Color.white
    let rim =
      isDark
      ? [Color.white.opacity(0.22), Color.white.opacity(0.08)]
      : [Color.white.opacity(0.95), Color.black.opacity(0.14)]

    Text(symbol)
      .font(.system(size: 11.5, weight: .medium))
      .foregroundStyle(.primary)
      .frame(width: 22, height: 22)
      .background(surface, in: shape)
      .overlay(
        shape.strokeBorder(
          LinearGradient(colors: rim, startPoint: .top, endPoint: .bottom),
          lineWidth: 0.75
        )
      )
      .background(
        shape
          .fill(Color.black.opacity(isDark ? 0.45 : 0.13))
          .offset(y: 1)
      )
      .shadow(
        color: .black.opacity(isDark ? 0.30 : 0.06),
        radius: 1.5,
        y: 1
      )
  }
}

/// Isolated empty-state stage holding hover state locally so pointer movement
/// never invalidates ManagerView's toolbar or window titlebar chrome.
private struct EmptyManagerStageView: View {
  let size: CGSize
  let onCreateNew: () -> Void
  @State private var pointer: CGPoint = .zero

  var body: some View {
    VStack(spacing: 12) {
      OpticalGlassTileView(pointer: pointer)

      VStack(spacing: 7) {
        Text("No machines yet")
          .font(.system(size: 16.5, weight: .semibold))

        HStack(spacing: 5) {
          Text("Press")
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
          Button(action: onCreateNew) {
            HStack(spacing: 3) {
              OpticalKeycap(symbol: "⌘")
              OpticalKeycap(symbol: "N")
            }
          }
          .buttonStyle(.plain)
          .help("Create a new virtual machine (⌘N)")
          Text("to create one")
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
        }
      }
    }
    .offset(y: -8)
    .padding(20)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .contentShape(Rectangle())
    .onContinuousHover(coordinateSpace: .local) { phase in
      switch phase {
      case .active(let loc):
        let nx = max(-1, min(1, (loc.x / max(1, size.width)) * 2 - 1))
        let ny = max(-1, min(1, (loc.y / max(1, size.height)) * 2 - 1))
        withAnimation(
          .interactiveSpring(response: 0.28, dampingFraction: 0.82)
        ) {
          pointer = CGPoint(x: nx, y: ny)
        }
      case .ended:
        withAnimation(.spring(response: 0.55, dampingFraction: 0.78)) {
          pointer = .zero
        }
      }
    }
  }
}

/// Optical Glass VM Manager window (`480 × 380 pt` default, freely resizable).
/// Shows a seamless Sliding Panes hero when empty and borderless inset-hover
/// rows inside a centered `maxWidth: 640 pt` readable column when populated.
struct ManagerView: View {
  let manager: VMManager
  let onAction: (VMRuntime, VMAction) -> Void
  let onCreateNew: () -> Void

  var body: some View {
    GeometryReader { proxy in
      ZStack {
        VetroTheme.canvasBackground.ignoresSafeArea()
        if manager.vms.isEmpty {
          EmptyManagerStageView(size: proxy.size, onCreateNew: onCreateNew)
        } else {
          machineListView
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height)
    }
    .navigationTitle("Vetro")
    .toolbarBackground(VetroTheme.canvasBackground, for: .windowToolbar)
    .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
    .toolbar {
      if #available(macOS 26.0, *) {
        ToolbarItem(placement: .automatic) { Spacer() }
          .sharedBackgroundVisibility(.hidden)
        ToolbarItem(placement: .primaryAction) {
          NewMachineToolbarButton(action: onCreateNew)
        }
        .sharedBackgroundVisibility(.hidden)
      } else {
        ToolbarItem(placement: .automatic) { Spacer() }
        ToolbarItem(placement: .primaryAction) {
          NewMachineToolbarButton(action: onCreateNew)
        }
      }
    }
  }

  private var machineListView: some View {
    ScrollView {
      LazyVStack(spacing: 4) {
        ForEach(manager.vms) { vm in
          VMRowView(vm: vm, onAction: onAction)
        }
      }
      .frame(maxWidth: 640)
      .padding(.horizontal, 12)
      .padding(.top, 8)
      .padding(.bottom, 16)
      .frame(maxWidth: .infinity)
      .animation(
        .spring(response: 0.24, dampingFraction: 0.85),
        value: manager.vms.map(\.id)
      )
    }
  }
}
