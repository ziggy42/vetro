import AppKit
import SwiftUI
import VetroCore

/// User actions originating from a VM card.
enum VMCardAction {
  case open, pause, resume, shutDown, forceStop, settings
}

/// Minimal Optical Glass VM card with concentric 16/6/10 radii and 2-line footer:
/// Line 1: Bare emoji + VM name + prominent blue action capsule + overflow menu.
/// Line 2: Calm status (+ opted-in exceptions in secondary text).
struct VMCardView: View {
  let vm: VMRuntime
  let onAction: (VMRuntime, VMCardAction) -> Void

  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    VStack(spacing: 0) {
      previewArea.padding([.top, .horizontal], 6)
      footerArea
    }
    .vetroGlassCard(cornerRadius: 16)
    .contextMenu { menuItems }
  }

  // MARK: - Preview Area

  private static let previewHeight: CGFloat = 198

  private var previewArea: some View {
    let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
    let rimColor =
      colorScheme == .dark
      ? Color.white.opacity(0.07)
      : Color.black.opacity(0.05)
    return Color.clear
      .frame(maxWidth: .infinity)
      .frame(height: Self.previewHeight)
      .overlay { previewContent }
      .clipped()
      .clipShape(shape)
      .overlay(shape.strokeBorder(rimColor, lineWidth: 0.75))
      .contentShape(shape)
      .onTapGesture { onAction(vm, .open) }
  }

  @ViewBuilder
  private var previewContent: some View {
    if let data = vm.thumbnailData, let nsImage = NSImage(data: data) {
      Image(nsImage: nsImage)
        .resizable()
        .scaledToFill()
        .saturation(vm.state == .paused ? 0.42 : 1.0)
        .opacity(
          vm.state == .running ? 1.0 : (vm.state == .paused ? 0.84 : 0.88)
        )
    } else {
      ZStack {
        LinearGradient(
          colors: VetroTheme.placeholderColors(
            for: vm.id,
            colorScheme: colorScheme
          ),
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        )
        LinearGradient(
          stops: [
            .init(
              color: .white.opacity(colorScheme == .dark ? 0.045 : 0.28),
              location: 0.0
            ),
            .init(color: .clear, location: 0.65),
          ],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        )
      }
    }
  }

  // MARK: - Two-Line Footer

  private var footerArea: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 7) {
        Text(vm.config.emoji)
          .font(.system(size: 17))

        Text(vm.config.name)
          .font(.system(size: 14.5, weight: .semibold))
          .lineLimit(1)
          .truncationMode(.tail)

        Spacer(minLength: 6)

        primaryActionButton

        Menu {
          menuItems
        } label: {
          Image(systemName: "ellipsis")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
            .background(Color.primary.opacity(0.06), in: Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 24, height: 24)
        .help("Machine actions")
      }
      .frame(height: 24)

      HStack(spacing: 6) {
        StatusDot(state: vm.state)
        Text(statusLineText)
          .font(.system(size: 12.5))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10.5)
  }

  @ViewBuilder
  private var primaryActionButton: some View {
    Group {
      if vm.state == .running || vm.state.isTransitioning {
        Button(primaryActionLabel) { onAction(vm, .open) }
      } else {
        Button(primaryActionLabel, systemImage: "play.fill") {
          onAction(vm, .open)
        }
      }
    }
    .buttonStyle(.borderedProminent)
    .buttonBorderShape(.capsule)
    .controlSize(.small)
    .disabled(vm.state.isTransitioning)
  }

  /// Displays human status plus only opted-in security/network exceptions.
  private var statusLineText: String {
    var parts = [vm.state.displayName]
    let sec = vm.config.security
    if sec.clipboardSharing { parts.append("Clipboard on") }
    if sec.hasSharedFolders {
      let count = sec.sharedFolders.count
      parts.append(count == 1 ? "Shared folder" : "\(count) shared folders")
    }
    if sec.networkMode.isIsolated { parts.append("Offline") }
    if sec.microphoneEnabled { parts.append("Mic on") }
    return parts.joined(separator: " · ")
  }

  @ViewBuilder
  private var menuItems: some View {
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
    }

    Button("Settings…", systemImage: "gearshape") { onAction(vm, .settings) }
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
