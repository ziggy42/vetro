import SwiftUI
import VetroCore

/// Sheet wizard for creating and launching a new virtual machine.
struct NewVMSheet: View {
  let manager: VMManager
  let onCreated: (VMRuntime) -> Void

  @Environment(\.dismiss) private var dismiss

  @State private var name: String
  @State private var emoji: String
  @State private var cpuCount: Int
  @State private var memoryGiB: Int
  @State private var diskSizeGiB: Int
  @State private var selectedISOPath: String?
  @State private var isoError: String?
  @State private var security: VMSecurityConfig = .default
  @State private var errorMessage: String?
  @State private var autoSuggestedName: String?

  init(
    manager: VMManager,
    initialISOPath: URL? = nil,
    onCreated: @escaping (VMRuntime) -> Void
  ) {
    self.manager = manager
    self.onCreated = onCreated
    let base = VMConfig.makeDefault()
    var initialName = base.name
    var initialEmoji = base.emoji
    var validatedISOPath: String?
    var initialISOError: String?
    var suggestedName: String?

    if let url = initialISOPath {
      do {
        let validated = try SecurityValidator.validateISOPath(url.path)
        validatedISOPath = validated.path
        if let suggestion = Self.suggestIdentity(
          for: validated.lastPathComponent
        ) {
          initialName = suggestion.name
          initialEmoji = suggestion.emoji
          suggestedName = suggestion.name
        }
      } catch {
        initialISOError = error.localizedDescription
      }
    }

    _name = State(initialValue: initialName)
    _emoji = State(initialValue: initialEmoji)
    _cpuCount = State(initialValue: base.cpuCount)
    _memoryGiB = State(initialValue: base.memoryGiB)
    _diskSizeGiB = State(initialValue: base.diskSizeGiB)
    _selectedISOPath = State(initialValue: validatedISOPath)
    _isoError = State(initialValue: initialISOError)
    _autoSuggestedName = State(initialValue: suggestedName)
  }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          MachineIdentityRow(emoji: $emoji, name: $name)
        }

        Section(
          content: {
            if let path = selectedISOPath {
              selectedISORow(path: path)
            } else {
              Button(action: chooseISO) {
                HStack(spacing: 10) {
                  Image(systemName: "opticaldiscdrive")
                    .foregroundStyle(.secondary)
                  Text("Choose Installer Image")
                    .font(.body.weight(.medium))
                  Spacer()
                  Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
            }
          },
          header: {
            Text("Installer Image")
          },
          footer: {
            if let isoError {
              Label(isoError, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            }
          }
        )

        HardwareSectionView(
          host: manager.hostResources,
          cpuCount: $cpuCount,
          memoryGiB: $memoryGiB,
          diskSizeGiB: $diskSizeGiB
        )

        SecuritySectionView(security: $security, collapsible: true)
      }
      .formStyle(.grouped)

      SheetErrorBanner(message: errorMessage)

      Divider()

      HStack {
        Button("Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Spacer()
        Button("Create & Start") { createAndStartMachine() }
          .buttonStyle(.borderedProminent)
          .keyboardShortcut(.defaultAction)
          .disabled(
            name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              || selectedISOPath == nil
          )
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 12)
    }
    .frame(width: 480, height: 500)
  }

  private func selectedISORow(path: String) -> some View {
    let filename = URL(fileURLWithPath: path).lastPathComponent
    let sizeText = VetroTheme.fileSizeBytes(at: path).map(
      VetroTheme.formatBytes
    )
    return HStack(spacing: 8) {
      Image(systemName: "opticaldiscdrive.fill")
        .foregroundStyle(Color.accentColor)
      Text(filename)
        .font(.callout.weight(.medium))
        .lineLimit(1)
        .truncationMode(.middle)
      if let sizeText {
        Text("(\(sizeText))")
          .font(.caption)
          .foregroundStyle(.secondary)
          .monospacedDigit()
          .fixedSize()
      }
      Spacer(minLength: 8)
      Button("Change") { chooseISO() }
        .buttonStyle(.borderless)
      Button(action: {
        selectedISOPath = nil
        isoError = nil
      }) {
        Image(systemName: "xmark.circle.fill")
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .help("Clear installer image")
    }
  }

  private func chooseISO() {
    isoError = nil
    errorMessage = nil
    guard
      let url = VetroTheme.pickPath(
        title: "Select Installer Image",
        prompt: "Choose",
        directories: false
      )
    else {
      return
    }
    do {
      let validated = try SecurityValidator.validateISOPath(url.path)
      selectedISOPath = validated.path
      let canSuggest = name == "Ubuntu Desktop" || name == autoSuggestedName
      if canSuggest,
        let suggestion = Self.suggestIdentity(for: validated.lastPathComponent)
      {
        name = suggestion.name
        emoji = suggestion.emoji
        autoSuggestedName = suggestion.name
      }
    } catch {
      isoError = error.localizedDescription
    }
  }

  private static func suggestIdentity(
    for filename: String
  ) -> (name: String, emoji: String)? {
    let lower = filename.lowercased()
    if lower.contains("ubuntu") && lower.contains("server") {
      return ("Ubuntu Server", "🖥️")
    }
    if lower.contains("ubuntu") {
      return ("Ubuntu Desktop", "🐧")
    }
    if lower.contains("fedora") {
      return ("Fedora Workstation", "🦊")
    }
    if lower.contains("debian") {
      return ("Debian Desktop", "🧪")
    }
    if lower.contains("arch") {
      return ("Arch Linux", "⚡")
    }
    return nil
  }

  private func createAndStartMachine() {
    errorMessage = nil
    guard let isoPath = selectedISOPath else {
      isoError = "Please choose an installer image (.iso)."
      return
    }
    let config = VMConfig(
      name: name,
      emoji: emoji,
      cpuCount: cpuCount,
      memoryGiB: memoryGiB,
      diskSizeGiB: diskSizeGiB,
      isoPath: isoPath,
      security: security
    )
    do {
      let runtime = try manager.createVM(config)
      dismiss()
      onCreated(runtime)
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}
