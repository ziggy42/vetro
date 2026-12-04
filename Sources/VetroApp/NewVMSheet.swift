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

  init(manager: VMManager, onCreated: @escaping (VMRuntime) -> Void) {
    self.manager = manager
    self.onCreated = onCreated
    let base = VMConfig.makeDefault()
    _name = State(initialValue: base.name)
    _emoji = State(initialValue: base.emoji)
    _cpuCount = State(initialValue: base.cpuCount)
    _memoryGiB = State(initialValue: base.memoryGiB)
    _diskSizeGiB = State(initialValue: base.diskSizeGiB)
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("New Machine")
          .font(.title3.weight(.semibold))
        Spacer()
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 14)

      Divider()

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
            Label("Boot Installer Image", systemImage: "opticaldiscdrive")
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

        SecuritySectionView(security: $security)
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
    .frame(width: 540, height: 610)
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
      if name == "Ubuntu Desktop" {
        let lower = validated.lastPathComponent.lowercased()
        if lower.contains("ubuntu") && lower.contains("server") {
          name = "Ubuntu Server"
        } else if lower.contains("fedora") {
          name = "Fedora Workstation"
        } else if lower.contains("debian") {
          name = "Debian Desktop"
        } else if lower.contains("arch") {
          name = "Arch Linux"
        }
      }
    } catch {
      isoError = error.localizedDescription
    }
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
