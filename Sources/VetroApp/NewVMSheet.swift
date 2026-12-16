import SwiftUI
import VetroCore

/// Sheet wizard for creating and launching a new virtual machine.
struct NewVMSheet: View {
  let manager: VMManager
  let initialISOPath: URL?
  let onCreated: (VMRuntime) -> Void

  @Environment(\.dismiss) private var dismiss

  @State private var name: String
  @State private var emoji: String
  @State private var cpuCount: Int
  @State private var memoryGiB: Int
  @State private var diskSizeGiB: Int
  @State private var selectedISOPath: String?
  @State private var selectedISOSizeText: String?
  @State private var showISOImporter = false
  @State private var isoError: String?
  @State private var security: VMSecurityConfig = .default
  @State private var errorMessage: String?
  @State private var autoSuggestedName: String?
  @State private var autoSuggestedEmoji: String?

  init(
    manager: VMManager,
    initialISOPath: URL? = nil,
    onCreated: @escaping (VMRuntime) -> Void
  ) {
    self.manager = manager
    self.initialISOPath = initialISOPath
    self.onCreated = onCreated
    let base = VMConfig.makeDefault()
    let initialName = Self.defaultMachineName(
      existing: manager.vms.map(\.config.name)
    )
    _name = State(initialValue: initialName)
    _emoji = State(initialValue: base.emoji)
    _cpuCount = State(initialValue: base.cpuCount)
    _memoryGiB = State(initialValue: base.memoryGiB)
    _diskSizeGiB = State(initialValue: base.diskSizeGiB)
    _autoSuggestedName = State(initialValue: initialName)
    _autoSuggestedEmoji = State(initialValue: base.emoji)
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
              Button {
                isoError = nil
                errorMessage = nil
                showISOImporter = true
              } label: {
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

        SharingSectionView(security: $security)

        NetworkSectionView(security: $security)

        SoundSectionView(security: $security)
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
    .frame(width: 480, height: 540)
    .fileImporter(
      isPresented: $showISOImporter,
      allowedContentTypes: VetroTheme.installerImageTypes
    ) { result in
      switch result {
      case .success(let url):
        applyISO(at: url)
      case .failure(let error):
        isoError = error.localizedDescription
      }
    }
    .task(id: initialISOPath) {
      if let url = initialISOPath {
        applyISO(at: url)
      }
    }
  }

  private func selectedISORow(path: String) -> some View {
    let filename = URL(fileURLWithPath: path).lastPathComponent
    return HStack(spacing: 8) {
      Image(systemName: "opticaldiscdrive.fill")
        .foregroundStyle(Color.accentColor)
      Text(filename)
        .font(.callout.weight(.medium))
        .lineLimit(1)
        .truncationMode(.middle)
      if let sizeText = selectedISOSizeText {
        Text("(\(sizeText))")
          .font(.caption)
          .foregroundStyle(.secondary)
          .monospacedDigit()
          .fixedSize()
      }
      Spacer(minLength: 8)
      Button("Change") {
        isoError = nil
        errorMessage = nil
        showISOImporter = true
      }
      .buttonStyle(.borderless)
      Button(action: {
        selectedISOPath = nil
        selectedISOSizeText = nil
        isoError = nil
      }) {
        Image(systemName: "xmark.circle.fill")
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Clear")
      .help("Clear installer image")
    }
  }

  private func applyISO(at url: URL) {
    isoError = nil
    errorMessage = nil
    do {
      let validated = try SecurityValidator.validateISOPath(url.path)
      selectedISOPath = validated.path
      let fileSize = try? validated.resourceValues(forKeys: [.fileSizeKey])
        .fileSize
      selectedISOSizeText = fileSize.map {
        VetroTheme.formatBytes(Int64($0))
      }
      let existingNames = manager.vms.map(\.config.name)
      let suggestion = Self.suggestIdentity(for: validated.lastPathComponent)
      if name == autoSuggestedName {
        let nextName =
          if let suggestion {
            VMStore.uniqueName(base: suggestion.name, existing: existingNames)
          } else {
            Self.defaultMachineName(existing: existingNames)
          }
        name = nextName
        autoSuggestedName = nextName
      }
      if emoji == autoSuggestedEmoji {
        let nextEmoji = suggestion?.emoji ?? "🐧"
        emoji = nextEmoji
        autoSuggestedEmoji = nextEmoji
      }
    } catch {
      isoError = error.localizedDescription
    }
  }

  private static func defaultMachineName(existing: [String]) -> String {
    let used = Set(
      existing.map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      }
    )
    var index = 1
    while used.contains("machine \(index)") { index += 1 }
    return "Machine \(index)"
  }

  /// Matches runs of letters, so `aarch64` never reads as Arch while
  /// `fedora41` still reads as Fedora.
  private static func suggestIdentity(
    for filename: String
  ) -> (name: String, emoji: String)? {
    let words = Set(
      filename.lowercased()
        .split { !$0.isLetter }
        .map(String.init)
    )
    if words.contains("ubuntu") {
      return words.contains("server")
        ? ("Ubuntu Server", "🖥️") : ("Ubuntu Desktop", "🐧")
    }
    if words.contains("fedora") { return ("Fedora Workstation", "🦊") }
    if words.contains("debian") { return ("Debian Desktop", "🧪") }
    if words.contains("arch") || words.contains("archlinux") {
      return ("Arch Linux", "⚡")
    }
    if words.contains("freebsd") { return ("FreeBSD", "😈") }
    if words.contains("alpine") { return ("Alpine Linux", "🏔️") }
    if words.contains("nixos") { return ("NixOS", "❄️") }
    if words.contains("kali") { return ("Kali Linux", "🐉") }
    if words.contains("rocky") { return ("Rocky Linux", "🪨") }
    if words.contains("almalinux") || words.contains("alma") {
      return ("AlmaLinux", "🐧")
    }
    if words.contains("opensuse") { return ("openSUSE", "🦎") }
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
