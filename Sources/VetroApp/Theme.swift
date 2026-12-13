import AppKit
import SwiftUI
import UniformTypeIdentifiers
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

  static let installerImageTypes: [UTType] = {
    let types = ["iso", "img"].compactMap { UTType(filenameExtension: $0) }
    return types.isEmpty ? [.diskImage] : types
  }()

  /// Copies plain text to the system pasteboard.
  @MainActor
  static func copyToPasteboard(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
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

extension VMSecurityConfig {
  /// Human-readable host-sharing flags shown on Manager rows and summaries.
  var hostSharingLabels: [String] {
    var parts: [String] = []
    if clipboardSharing {
      parts.append("Clipboard on")
    }
    if hasSharedFolders {
      let count = sharedFolders.count
      parts.append(count == 1 ? "Shared folder" : "\(count) shared folders")
    }
    if microphoneEnabled {
      parts.append("Mic on")
    }
    return parts
  }

  /// Concise summary displayed in collapsed Security disclosure headers.
  var summaryText: String {
    if self == .default {
      return "Private by default"
    }
    var parts = hostSharingLabels
    if networkMode.isIsolated {
      parts.append("Isolated")
    }
    if !audioOutputEnabled {
      parts.append("Audio off")
    }
    return parts.isEmpty ? "Customized" : parts.joined(separator: " · ")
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
  var isLockedExternally: Bool = false

  var body: some View {
    if isLockedExternally && !state.isActive {
      Circle()
        .fill(Color.green)
        .frame(width: 7, height: 7)
    } else if state.isTransitioning {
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
  var isLockedExternally: Bool = false

  private var labelText: String {
    isLockedExternally && !state.isActive
      ? "Running in CLI"
      : state.displayName
  }

  var body: some View {
    HStack(spacing: 5) {
      StatusDot(state: state, isLockedExternally: isLockedExternally)
      Text(labelText)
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
