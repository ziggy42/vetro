import AppKit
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
          .accessibilityLabel("New Machine")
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
  @Binding var selectedVMID: UUID?
  var isModalPresented: Bool = false
  let onAction: (VMRuntime, VMAction) -> Void
  let onCreateNew: () -> Void
  let onDropISO: @MainActor (URL) -> Void

  @State private var canvasSize: CGSize = .zero
  @State private var isDropTargeted = false
  @FocusState private var isKeyboardFocused: Bool

  var body: some View {
    ZStack {
      VetroTheme.canvasBackground.ignoresSafeArea()
      if manager.vms.isEmpty {
        EmptyManagerStageView(size: canvasSize, onCreateNew: onCreateNew)
      } else {
        machineListView
      }
      if isDropTargeted {
        dropOverlay
          .transition(.opacity)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .simultaneousGesture(
      TapGesture().onEnded {
        if selectedVMID != nil {
          selectedVMID = nil
        }
      }
    )
    .onGeometryChange(for: CGSize.self) {
      $0.size
    } action: {
      canvasSize = $0
    }
    .animation(.easeOut(duration: 0.14), value: isDropTargeted)
    .focusable()
    .focusEffectDisabled()
    .focused($isKeyboardFocused)
    .onChange(of: isModalPresented, initial: true) { _, presented in
      if !presented {
        isKeyboardFocused = true
        manager.refreshExternalStates()
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(
        for: NSApplication.didBecomeActiveNotification
      )
    ) { _ in
      manager.refreshExternalStates()
    }
    .onChange(of: manager.vms.isEmpty) { _, isEmpty in
      if !isEmpty && !isModalPresented { isKeyboardFocused = true }
    }
    .onKeyPress(.downArrow) { moveSelection(delta: 1) }
    .onKeyPress(.upArrow) { moveSelection(delta: -1) }
    .onKeyPress(.return) { openSelectedMachine() }
    .onKeyPress(.escape) { clearSelection() }
    .onKeyPress(keys: [.delete]) { press in
      deleteSelectedMachine(press)
    }
    .dropDestination(for: URL.self) { urls, _ in
      guard !isModalPresented,
        let url = urls.first(where: {
          let ext = $0.pathExtension.lowercased()
          return ext == "iso" || ext == "img"
        })
      else {
        return false
      }
      onDropISO(url)
      return true
    } isTargeted: { targeted in
      isDropTargeted = !isModalPresented && targeted
    }
    .navigationTitle("Vetro")
    .toolbar(removing: .title)
    .toolbarBackground(VetroTheme.canvasBackground, for: .windowToolbar)
    .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
    .containerBackground(VetroTheme.canvasBackground, for: .window)
    .toolbar {
      ToolbarItem(placement: .automatic) { Spacer() }
        .sharedBackgroundVisibility(.hidden)
      ToolbarItem(placement: .primaryAction) {
        NewMachineToolbarButton(action: onCreateNew)
          .padding(.trailing, 8)
      }
      .sharedBackgroundVisibility(.hidden)
    }
  }

  private var machineListView: some View {
    ScrollViewReader { scrollProxy in
      ScrollView {
        LazyVStack(spacing: 4) {
          ForEach(manager.vms) { vm in
            VMRowView(
              vm: vm,
              isSelected: selectedVMID == vm.id,
              onAction: onAction
            )
            .id(vm.id)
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
      .scrollEdgeEffectStyle(.none, for: .top)
      .onChange(of: selectedVMID) { _, newID in
        if let newID {
          withAnimation(.easeOut(duration: 0.14)) {
            scrollProxy.scrollTo(newID)
          }
        }
      }
    }
  }

  private var dropOverlay: some View {
    let haloShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    return ZStack {
      haloShape
        .fill(Color.accentColor.opacity(0.06))
        .overlay(
          haloShape.strokeBorder(
            Color.accentColor.opacity(0.55),
            lineWidth: 1.5
          )
        )
        .padding(8)

      HStack(spacing: 8) {
        Image(systemName: "opticaldiscdrive.fill")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(Color.accentColor)
        Text("Drop to create machine")
          .font(.system(size: 13, weight: .semibold))
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(.ultraThinMaterial, in: Capsule())
      .overlay(
        Capsule()
          .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
      )
      .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
    }
    .allowsHitTesting(false)
  }

  private func moveSelection(delta: Int) -> KeyPress.Result {
    guard !isModalPresented else { return .ignored }
    let vms = manager.vms
    guard !vms.isEmpty else { return .ignored }
    if let currentID = selectedVMID,
      let index = vms.firstIndex(where: { $0.id == currentID })
    {
      let nextIndex = max(0, min(vms.count - 1, index + delta))
      selectedVMID = vms[nextIndex].id
    } else {
      selectedVMID = delta > 0 ? vms.first?.id : vms.last?.id
    }
    return .handled
  }

  private func openSelectedMachine() -> KeyPress.Result {
    guard !isModalPresented else { return .ignored }
    let target: VMRuntime?
    if let id = selectedVMID, let match = manager.vm(for: id) {
      target = match
    } else if manager.vms.count == 1 {
      target = manager.vms.first
    } else {
      target = nil
    }
    guard let target, !target.isLockedExternally else { return .ignored }
    onAction(target, .open)
    return .handled
  }

  private func clearSelection() -> KeyPress.Result {
    guard !isModalPresented, selectedVMID != nil else { return .ignored }
    selectedVMID = nil
    return .handled
  }

  private func deleteSelectedMachine(_ press: KeyPress) -> KeyPress.Result {
    guard !isModalPresented,
      press.modifiers == .command,
      let id = selectedVMID,
      let target = manager.vm(for: id),
      !target.isLockedExternally
    else {
      return .ignored
    }
    onAction(target, .delete)
    return .handled
  }
}
