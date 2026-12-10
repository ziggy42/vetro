import AppKit
import SwiftUI
import VetroCore

/// Shared Optical Glass design tokens, formatters, and native panel helpers.
enum VetroTheme {
  static let consoleBackdrop = Color.black

  /// Dynamic NSColor matching Optical Glass canvas (`#F4F5F7` Light / `#14161A` Dark).
  static let canvasNSColor = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      ? NSColor(red: 0.078, green: 0.086, blue: 0.102, alpha: 1)
      : NSColor(red: 0.957, green: 0.961, blue: 0.969, alpha: 1)
  }

  /// Unified Optical Glass canvas color for Gallery, Full Screen, and Console chrome.
  static let canvasBackground = Color(nsColor: canvasNSColor)

  static let curatedEmojis: [String] = [
    "🐧", "🦊", "🔬", "🛠️", "🔒", "🧪",
    "📦", "🌐", "🖥️", "⚡", "🛡️", "📁",
    "🚀", "🧠", "🎨", "📡", "🧱", "🧊",
  ]

  private static let darkPlaceholders: [(Color, Color)] = [
    (rgb(0.098, 0.114, 0.141), rgb(0.071, 0.082, 0.106)),
    (rgb(0.110, 0.118, 0.141), rgb(0.075, 0.082, 0.102)),
    (rgb(0.090, 0.110, 0.137), rgb(0.063, 0.078, 0.102)),
    (rgb(0.106, 0.114, 0.133), rgb(0.075, 0.078, 0.094)),
  ]

  private static let lightPlaceholders: [(Color, Color)] = [
    (rgb(0.925, 0.937, 0.957), rgb(0.886, 0.906, 0.937)),
    (rgb(0.937, 0.937, 0.953), rgb(0.898, 0.906, 0.933)),
    (rgb(0.918, 0.933, 0.953), rgb(0.875, 0.898, 0.929)),
    (rgb(0.941, 0.941, 0.933), rgb(0.902, 0.906, 0.894)),
  ]

  static func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1)
    -> Color
  {
    Color(red: r, green: g, blue: b, opacity: a)
  }

  static func cardSurface(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark ? rgb(0.118, 0.129, 0.157) : .white
  }

  static func statusColor(for state: VMState) -> Color {
    switch state {
    case .running: return .green
    case .paused, .pausing, .resuming, .starting, .stopping: return .orange
    case .error: return .red
    case .stopped: return .secondary
    }
  }

  static func formatBytes(_ bytes: Int64) -> String {
    bytes.formatted(
      .byteCount(
        style: .binary,
        allowedUnits: [.mb, .gb, .tb],
        spellsOutZero: false
      )
    )
  }

  static func fileSizeBytes(at path: String) -> Int64? {
    let values = try? URL(fileURLWithPath: path)
      .resourceValues(forKeys: [.fileSizeKey])
    return values?.fileSize.map(Int64.init)
  }

  /// Curated 4-step optical-neutral placeholder tints for unbooted VMs.
  static func placeholderColors(
    for id: UUID,
    colorScheme: ColorScheme
  ) -> [Color] {
    let palette = colorScheme == .dark ? darkPlaceholders : lightPlaceholders
    let pair = palette[Int(id.uuid.0) % palette.count]
    return [pair.0, pair.1]
  }

  /// Displays a standard macOS NSOpenPanel to select a file or folder.
  @MainActor
  static func pickPath(
    title: String,
    prompt: String,
    directories: Bool
  ) -> URL? {
    let panel = NSOpenPanel()
    panel.title = title
    panel.prompt = prompt
    panel.canChooseFiles = !directories
    panel.canChooseDirectories = directories
    panel.canCreateDirectories = directories
    return panel.runModal() == .OK ? panel.url : nil
  }
}

/// Compact lifecycle dot (or mini spinner while transitioning).
struct StatusDot: View {
  let state: VMState

  var body: some View {
    if state.isTransitioning {
      ProgressView()
        .controlSize(.mini)
        .scaleEffect(0.68)
        .frame(width: 8, height: 8)
    } else {
      Circle()
        .fill(VetroTheme.statusColor(for: state))
        .frame(width: 7, height: 7)
    }
  }
}

/// Frosted status indicator capsule displayed in settings.
struct StatusCapsule: View {
  let state: VMState

  var body: some View {
    HStack(spacing: 5) {
      StatusDot(state: state)
      Text(state.displayName)
        .font(.system(size: 11, weight: .semibold))
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 4)
    .background(.regularMaterial, in: Capsule())
    .overlay(
      Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
    )
  }
}

/// Elevated Optical Glass card container with hairline rim and dual shadows.
struct OpticalCardModifier: ViewModifier {
  let cornerRadius: CGFloat
  @Environment(\.colorScheme) private var colorScheme

  func body(content: Content) -> some View {
    let isDark = colorScheme == .dark
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    let rim =
      isDark
      ? [Color.white.opacity(0.10), Color.white.opacity(0.05)]
      : [Color.black.opacity(0.05), Color.black.opacity(0.09)]
    content
      .background(shape.fill(VetroTheme.cardSurface(for: colorScheme)))
      .clipShape(shape)
      .overlay(
        shape.strokeBorder(
          LinearGradient(colors: rim, startPoint: .top, endPoint: .bottom),
          lineWidth: 1
        )
      )
      .shadow(
        color: .black.opacity(isDark ? 0.28 : 0.06),
        radius: isDark ? 14 : 10,
        y: isDark ? 6 : 3
      )
      .shadow(color: isDark ? .clear : .black.opacity(0.03), radius: 2, y: 1)
  }
}

extension View {
  func vetroGlassCard(cornerRadius: CGFloat) -> some View {
    modifier(OpticalCardModifier(cornerRadius: cornerRadius))
  }
}
