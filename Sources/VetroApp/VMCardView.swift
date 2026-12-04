import AppKit
import SwiftUI
import VetroCore

/// Visual density tier for a VM card obeying concentric radii (outer = inner + inset).
enum VMCardTier {
  case hero, split, grid

  var outerCornerRadius: CGFloat { self == .hero ? 20 : 16 }
  var previewCornerRadius: CGFloat { self == .hero ? 12 : 10 }
  var bezelInset: CGFloat { self == .hero ? 8 : 6 }

  var emojiBadgeSize: CGFloat {
    switch self {
    case .hero: return 36
    case .split: return 32
    case .grid: return 28
    }
  }

  var titleFont: Font {
    switch self {
    case .hero: return .system(size: 20, weight: .semibold)
    case .split: return .system(size: 16.5, weight: .semibold)
    case .grid: return .system(size: 14.5, weight: .semibold)
    }
  }
}

/// User actions originating from a VM card.
enum VMCardAction {
  case open, pause, resume, shutDown, forceStop, settings
}

/// Minimal Optical Glass VM card with concentric preview and 2-line footer:
/// Line 1: Emoji + VM name + primary capsule action + circular overflow menu.
/// Line 2: Calm status (+ opted-in exceptions in secondary text).
struct VMCardView: View {
  let vm: VMRuntime
  let tier: VMCardTier
  var fixedPreviewHeight: CGFloat? = nil
  let onAction: (VMRuntime, VMCardAction) -> Void

  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    VStack(spacing: 0) {
      previewArea.padding([.top, .horizontal], tier.bezelInset)
      footerArea
    }
    .vetroGlassCard(cornerRadius: tier.outerCornerRadius)
    .contextMenu { menuItems }
  }

  // MARK: - Preview Area

  private var previewArea: some View {
    let shape = RoundedRectangle(
      cornerRadius: tier.previewCornerRadius,
      style: .continuous
    )
    return
      previewContent
      .frame(maxWidth: .infinity)
      .frame(height: fixedPreviewHeight)
      .aspectRatio(
        fixedPreviewHeight == nil ? 16.0 / 10.0 : nil,
        contentMode: .fill
      )
      .clipped()
      .clipShape(shape)
      .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
      .contentShape(shape)
      .onTapGesture { onAction(vm, .open) }
  }

  @ViewBuilder
  private var previewContent: some View {
    if let data = vm.thumbnailData, let nsImage = NSImage(data: data) {
      Image(nsImage: nsImage)
        .resizable()
        .aspectRatio(contentMode: .fill)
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
        VStack(spacing: tier == .hero ? 10 : 6) {
          Text(vm.config.emoji).font(.system(size: tier == .hero ? 52 : 34))
          if let isoName = vm.attachedISOName {
            Text(isoName)
              .font(tier == .hero ? .callout : .caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
              .padding(.horizontal, 20)
          }
        }
      }
    }
  }

  // MARK: - Two-Line Footer

  private var footerArea: some View {
    VStack(alignment: .leading, spacing: tier == .hero ? 10 : 8) {
      HStack(spacing: tier == .hero ? 12 : 8) {
        Text(vm.config.emoji)
          .font(.system(size: tier.emojiBadgeSize * 0.58))
          .frame(width: tier.emojiBadgeSize, height: tier.emojiBadgeSize)
          .background(
            Color.primary.opacity(0.055),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
          )

        Text(vm.config.name)
          .font(tier.titleFont)
          .lineLimit(1)
          .truncationMode(.tail)

        Spacer(minLength: 6)

        if tier == .hero {
          Button(
            primaryActionLabel,
            systemImage: vm.state == .running ? "macwindow" : "play.fill"
          ) { onAction(vm, .open) }
          .buttonStyle(.borderedProminent)
          .buttonBorderShape(.capsule)
          .controlSize(.regular)
          .disabled(vm.state.isTransitioning)
        } else {
          Button {
            onAction(vm, .open)
          } label: {
            Text(compactActionLabel).font(.caption.weight(.semibold))
          }
          .buttonStyle(.bordered)
          .buttonBorderShape(.capsule)
          .controlSize(.small)
          .disabled(vm.state.isTransitioning)
        }

        Menu {
          menuItems
        } label: {
          Image(systemName: "ellipsis")
            .font(.system(size: 12.5, weight: .semibold))
            .frame(width: 26, height: 26)
            .background(Color.primary.opacity(0.06), in: Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 26)
        .help("Machine actions")
      }

      HStack(spacing: 6) {
        StatusDot(state: vm.state)
        Text(statusLineText)
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
      }
    }
    .padding(.horizontal, tier == .hero ? 16 : 12)
    .padding(.vertical, tier == .hero ? 14 : 11)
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

  private var compactActionLabel: String {
    vm.state == .running ? "Open" : (vm.state == .paused ? "Resume" : "Start")
  }
}
