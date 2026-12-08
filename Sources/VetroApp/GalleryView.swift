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

/// Adaptive Optical Glass VM gallery scaling seamlessly from 0 to N VMs.
struct GalleryView: View {
  let manager: VMManager
  let onCardAction: (VMRuntime, VMCardAction) -> Void
  let onCreateNew: () -> Void

  var body: some View {
    GeometryReader { proxy in
      ZStack {
        VetroTheme.canvasBackground.ignoresSafeArea()
        content(in: proxy.size)
          .animation(
            .spring(response: 0.24, dampingFraction: 0.85),
            value: manager.vms.map(\.id)
          )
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

  // MARK: - Adaptive Stage

  @ViewBuilder
  private func content(in size: CGSize) -> some View {
    let vms = manager.vms
    switch vms.count {
    case 0: EmptyGalleryStageView(size: size)
    case 1: heroLayout(vm: vms[0], size: size)
    case 2: splitLayout(vms: vms, size: size)
    case 3, 4: showcaseGridLayout(vms: vms, size: size)
    default: multiColumnGridLayout(vms: vms)
    }
  }

  private func centeredStage<Content: View>(
    minHeight: CGFloat,
    topMin: CGFloat = 20,
    @ViewBuilder content: () -> Content
  ) -> some View {
    ScrollView {
      VStack {
        Spacer(minLength: topMin)
        content()
        Spacer(minLength: 24)
      }
      .frame(maxWidth: .infinity, minHeight: minHeight)
    }
  }

  private func heroLayout(vm: VMRuntime, size: CGSize) -> some View {
    let cardWidth = max(480, min(size.width - 96, 860))
    let previewHeight = max(
      260,
      min((cardWidth - 16) * 0.625, size.height - 180)
    )
    return centeredStage(minHeight: size.height, topMin: 16) {
      VMCardView(
        vm: vm,
        tier: .hero,
        fixedPreviewHeight: previewHeight,
        onAction: onCardAction
      )
      .frame(width: cardWidth)
    }
  }

  private func splitLayout(vms: [VMRuntime], size: CGSize) -> some View {
    let stageWidth = min(size.width - 88, 1_140)
    let cardWidth = max(300, (stageWidth - 24) / 2)
    let previewHeight = max(
      190,
      min((cardWidth - 12) * 0.625, min(size.height - 200, 360))
    )
    return centeredStage(minHeight: size.height) {
      if size.width >= 740 {
        HStack(spacing: 24) {
          ForEach(vms) { vm in
            VMCardView(
              vm: vm,
              tier: .split,
              fixedPreviewHeight: previewHeight,
              onAction: onCardAction
            )
          }
        }
        .frame(width: stageWidth)
      } else {
        VStack(spacing: 20) {
          ForEach(vms) { vm in
            VMCardView(vm: vm, tier: .split, onAction: onCardAction)
          }
        }
        .padding(.horizontal, 28)
      }
    }
  }

  private func showcaseGridLayout(vms: [VMRuntime], size: CGSize) -> some View {
    let threeAcross = vms.count == 3 && size.width >= 1_060
    let stageWidth =
      threeAcross ? min(size.width - 72, 1_260) : min(size.width - 88, 1_080)
    let columns = Array(
      repeating: GridItem(.flexible(), spacing: 20),
      count: threeAcross ? 3 : 2
    )
    return centeredStage(minHeight: size.height) {
      LazyVGrid(columns: columns, spacing: 20) {
        ForEach(vms) { vm in
          VMCardView(vm: vm, tier: .grid, onAction: onCardAction)
        }
      }
      .frame(maxWidth: stageWidth)
      .padding(.horizontal, 24)
    }
  }

  private func multiColumnGridLayout(vms: [VMRuntime]) -> some View {
    let columns = [GridItem(.adaptive(minimum: 260, maximum: 340), spacing: 20)]
    return ScrollView {
      LazyVGrid(columns: columns, spacing: 20) {
        ForEach(vms) { vm in
          VMCardView(vm: vm, tier: .grid, onAction: onCardAction)
        }
      }
      .padding(28)
    }
  }
}
