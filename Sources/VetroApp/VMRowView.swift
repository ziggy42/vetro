import SwiftUI
import VetroCore

/// User actions originating from a VM row, context menu, or Menu Bar submenu.
enum VMAction {
  case open, pause, resume, shutDown, forceStop, copyIP, settings, showInFinder,
    delete
}

/// Canonical VM quick-action menu shared across the Manager `⋯` button, row
/// context menu, and macOS Menu Bar tray submenus so actions never drift.
struct VMQuickActionsMenuContent: View {
  let vm: VMRuntime
  var includePrimaryAction: Bool = false
  let onAction: (VMRuntime, VMAction) -> Void

  var body: some View {
    if includePrimaryAction {
      if vm.state.isActive {
        Button("Open", systemImage: "macwindow") { onAction(vm, .open) }
      } else {
        Button("Start", systemImage: "play.fill") { onAction(vm, .open) }
      }
      Divider()
    }

    if vm.state == .running {
      Button("Pause", systemImage: "pause.fill") { onAction(vm, .pause) }
      Button("Shut Down", systemImage: "power") { onAction(vm, .shutDown) }
    } else if vm.state == .paused {
      Button("Resume", systemImage: "play.fill") { onAction(vm, .resume) }
    }

    if vm.state.isActive {
      Button("Force Stop", systemImage: "stop.circle") {
        onAction(vm, .forceStop)
      }
      Divider()
      if let ip = vm.ipAddress, !ip.isEmpty {
        Button("Copy IP Address", systemImage: "doc.on.doc") {
          onAction(vm, .copyIP)
        }
      }
    }

    Button("Settings…", systemImage: "gearshape") { onAction(vm, .settings) }
    Button("Show in Finder", systemImage: "folder") {
      onAction(vm, .showInFinder)
    }

    Divider()

    Button("Delete…", systemImage: "trash", role: .destructive) {
      onAction(vm, .delete)
    }
  }
}

/// Borderless inset-hover VM list row (`64 pt` height, `12 pt` rounded hover /
/// active pill) with a laser-aligned `38 × 38 pt` Optical Glass squircle and
/// an App-Store-style tinted-to-solid hover CTA rail.
struct VMRowView: View {
  let vm: VMRuntime
  var isSelected: Bool = false
  let onAction: (VMRuntime, VMAction) -> Void

  @Environment(\.colorScheme) private var colorScheme
  @State private var isHovered = false

  private var isDark: Bool { colorScheme == .dark }
  private var isRunning: Bool { vm.state == .running }
  private var isActive: Bool { vm.state.isActive }

  var body: some View {
    let pillShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    HStack(spacing: 12) {
      squircleBadge

      VStack(alignment: .leading, spacing: 2.5) {
        Text(vm.config.name)
          .font(.system(size: 14, weight: .semibold))
          .lineLimit(1)
          .truncationMode(.tail)

        HStack(spacing: 5.5) {
          StatusDot(state: vm.state)
          Text(statusLineText)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }

      Spacer(minLength: 10)

      primaryActionButton

      Menu {
        VMQuickActionsMenuContent(vm: vm, onAction: onAction)
      } label: {
        Image(systemName: "ellipsis")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.secondary)
          .frame(width: 26, height: 26)
          .background(Color.primary.opacity(0.06), in: Circle())
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .frame(width: 26, height: 26)
      .help("Machine actions")
    }
    .padding(.horizontal, 12)
    .frame(height: 64)
    .background(rowBackground(shape: pillShape))
    .clipShape(pillShape)
    .overlay {
      if isSelected {
        pillShape.strokeBorder(
          Color.accentColor.opacity(isDark ? 0.55 : 0.45),
          lineWidth: 1.25
        )
      }
    }
    .contentShape(pillShape)
    .onHover { isHovered = $0 }
    .onTapGesture { onAction(vm, .open) }
    .contextMenu {
      VMQuickActionsMenuContent(vm: vm, onAction: onAction)
    }
  }

  private func rowBackground(shape: RoundedRectangle) -> some View {
    ZStack {
      if isRunning {
        shape.fill(Color.green.opacity(isDark ? 0.11 : 0.08))
      } else if isActive {
        shape.fill(Color.orange.opacity(isDark ? 0.11 : 0.08))
      }
      if isSelected {
        shape.fill(
          Color.primary.opacity(
            isActive ? (isDark ? 0.03 : 0.025) : (isDark ? 0.08 : 0.055)
          )
        )
      } else if isHovered {
        shape.fill(
          Color.primary.opacity(
            isActive ? (isDark ? 0.03 : 0.025) : (isDark ? 0.055 : 0.04)
          )
        )
      }
    }
  }

  /// Laser-aligned 38×38 pt Optical Glass squircle used on every row state.
  private var squircleBadge: some View {
    let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
    let surface = isDark ? VetroTheme.rgb(0.133, 0.149, 0.188) : Color.white
    let activeColor: Color? = isRunning ? .green : (isActive ? .orange : nil)
    let rim: [Color] =
      if let activeColor {
        [activeColor.opacity(0.45), activeColor.opacity(0.22)]
      } else if isDark {
        [Color.white.opacity(0.18), Color.white.opacity(0.06)]
      } else {
        [Color.white.opacity(0.92), Color.black.opacity(0.10)]
      }

    return Text(vm.config.emoji)
      .font(.system(size: 22))
      .frame(width: 38, height: 38)
      .background {
        ZStack {
          shape.fill(surface)
          if let activeColor {
            shape.fill(activeColor.opacity(isDark ? 0.14 : 0.09))
          }
        }
      }
      .clipShape(shape)
      .overlay(
        shape.strokeBorder(
          LinearGradient(colors: rim, startPoint: .top, endPoint: .bottom),
          lineWidth: activeColor == nil ? 0.75 : 1.0
        )
      )
      .shadow(
        color: .black.opacity(isDark ? 0.25 : 0.05),
        radius: isDark ? 4 : 3,
        y: isDark ? 2 : 1
      )
  }

  /// Fixed 74×26 pt trailing capsule CTA: tinted blue when stopped (promoting
  /// smoothly to solid blue on row hover), solid blue when active.
  private var primaryActionButton: some View {
    let isProminent = isActive || isHovered
    let fillColor =
      isProminent
      ? Color.accentColor
      : Color.accentColor.opacity(isDark ? 0.18 : 0.13)
    let labelColor: Color = isProminent ? .white : Color.accentColor

    return Button {
      onAction(vm, .open)
    } label: {
      HStack(spacing: 4) {
        if !isRunning && !vm.state.isTransitioning {
          Image(systemName: "play.fill")
            .font(.system(size: 9.5, weight: .semibold))
        }
        Text(primaryActionLabel)
          .font(.system(size: 12, weight: .semibold))
      }
      .foregroundStyle(labelColor)
      .padding(.horizontal, 12)
      .frame(minWidth: 74, minHeight: 26)
      .background(fillColor, in: Capsule())
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .disabled(vm.state.isTransitioning)
    .opacity(vm.state.isTransitioning ? 0.65 : 1.0)
    .animation(.easeOut(duration: 0.12), value: isProminent)
  }

  /// Displays human status plus only opted-in host-sharing badges.
  private var statusLineText: String {
    var parts = [vm.state.displayName]
    let sec = vm.config.security
    if sec.clipboardSharing { parts.append("Clipboard on") }
    if sec.hasSharedFolders {
      let count = sec.sharedFolders.count
      parts.append(count == 1 ? "Shared folder" : "\(count) shared folders")
    }
    if sec.microphoneEnabled { parts.append("Mic on") }
    return parts.joined(separator: " · ")
  }

  private var primaryActionLabel: String {
    switch vm.state {
    case .running: return "Open"
    case .paused: return "Resume"
    case .starting: return "Starting…"
    case .stopping: return "Stopping…"
    default: return "Start"
    }
  }
}
