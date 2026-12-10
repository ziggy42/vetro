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

/// Isolated empty-state stage holding hover state locally so pointer movement
/// never invalidates GalleryView's toolbar or window titlebar chrome.
private struct EmptyGalleryStageView: View {
  let size: CGSize
  @State private var pointer: CGPoint = .zero

  var body: some View {
    VStack(spacing: 14) {
      OpticalGlassTileView(pointer: pointer)
      VStack(spacing: 5) {
        Text("No machines yet")
          .font(.system(size: 16, weight: .medium))
        Text("Create your first machine with ⌘N")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
      }
    }
    .offset(y: -14)
    .padding(28)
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

/// Unified Optical Glass VM gallery with a consistent top-left adaptive grid.
struct GalleryView: View {
  let manager: VMManager
  let onCardAction: (VMRuntime, VMCardAction) -> Void
  let onCreateNew: () -> Void

  private static let cardWidth: CGFloat = 328
  private static let gridSpacing: CGFloat = 20
  private static let horizontalPadding: CGFloat = 28

  var body: some View {
    GeometryReader { proxy in
      let availableWidth = max(
        0,
        proxy.size.width - Self.horizontalPadding * 2
      )
      let columnCount = max(
        1,
        Int(
          (availableWidth + Self.gridSpacing)
            / (Self.cardWidth + Self.gridSpacing)
        )
      )
      let columns = Array(
        repeating: GridItem(
          .fixed(Self.cardWidth),
          spacing: Self.gridSpacing,
          alignment: .top
        ),
        count: columnCount
      )

      ZStack {
        VetroTheme.canvasBackground.ignoresSafeArea()
        if manager.vms.isEmpty {
          EmptyGalleryStageView(size: proxy.size)
        } else {
          ScrollView {
            LazyVGrid(
              columns: columns,
              alignment: .leading,
              spacing: Self.gridSpacing
            ) {
              ForEach(manager.vms) { vm in
                VMCardView(vm: vm, onAction: onCardAction)
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.top, 18)
            .padding(.bottom, 28)
          }
          .animation(
            .spring(response: 0.24, dampingFraction: 0.85),
            value: manager.vms.map(\.id)
          )
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height)
    }
    .navigationTitle("")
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
}
