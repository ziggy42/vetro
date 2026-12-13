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

  /// Unified Optical Glass canvas color for Manager, Full Screen, and Console chrome.
  static let canvasBackground = Color(nsColor: canvasNSColor)

  static let curatedEmojis: [String] = [
    "🐧", "🦊", "🔬", "🛠️", "🔒", "🧪",
    "📦", "🌐", "🖥️", "⚡", "🛡️", "📁",
    "🚀", "🧠", "🎨", "📡", "🧱", "🧊",
  ]

  static func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1)
    -> Color
  {
    Color(red: r, green: g, blue: b, opacity: a)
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

  @MainActor
  static func deleteConfirmationMessage(for vm: VMRuntime?) -> String {
    guard let vm else { return "" }
    let detail =
      vm.diskUsageBytes().map {
        " (\(formatBytes($0.allocated)) on disk)"
      } ?? ""
    return "This permanently deletes the machine configuration and disk"
      + "\(detail). This cannot be undone."
  }
}

extension Binding where Value == Bool {
  /// Projects an optional binding to a presentation boolean that clears to nil.
  @MainActor
  static func isPresent<T: Sendable>(_ source: Binding<T?>) -> Binding<Bool> {
    Binding(
      get: { source.wrappedValue != nil },
      set: { if !$0 { source.wrappedValue = nil } }
    )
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
