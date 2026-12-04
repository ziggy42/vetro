import AppKit
import SwiftUI
import VetroCore

/// Calm single-page settings sheet mirroring NewVMSheet's grouped Form layout.
struct VMSettingsSheet: View {
  let vm: VMRuntime
  let manager: VMManager
  let onRequestDelete: (VMRuntime) -> Void

  @Environment(\.dismiss) private var dismiss

  @State private var draft: VMConfig
  @State private var currentIPAddress: String?
  @State private var errorMessage: String?

  private var isActive: Bool {
    vm.state.isActive
  }

  init(
    vm: VMRuntime,
    manager: VMManager,
    onRequestDelete: @escaping (VMRuntime) -> Void
  ) {
    self.vm = vm
    self.manager = manager
    self.onRequestDelete = onRequestDelete
    _draft = State(initialValue: vm.config)
    _currentIPAddress = State(initialValue: vm.ipAddress)
  }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          MachineIdentityRow(
            emoji: $draft.emoji,
            name: $draft.name,
            status: vm.state
          )
        }

        HardwareSectionView(
          host: manager.hostResources,
          cpuCount: $draft.cpuCount,
          memoryGiB: $draft.memoryGiB,
          diskSizeGiB: $draft.diskSizeGiB,
          minDiskGiB: max(
            SecurityValidator.minDiskSizeGiB,
            vm.config.diskSizeGiB
          ),
          disabled: isActive
        )

        SecuritySectionView(security: $draft.security, disabled: isActive)

        Section(
          content: {
            if let ip = currentIPAddress {
              LabeledContent("IP Address") {
                HStack(spacing: 6) {
                  Text(ip)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                  CopyButton(value: ip, helpText: "Copy IP address")
                }
              }
            }

            if let isoName = vm.attachedISOName {
              LabeledContent("Installer Image") {
                HStack(spacing: 8) {
                  Text(isoName)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                  Button("Eject") { ejectLiveISO() }
                    .controlSize(.small)
                }
              }
            }

            if let usage = vm.diskUsageBytes() {
              LabeledContent("Storage") {
                HStack(spacing: 8) {
                  Text(
                    "\(vm.config.diskSizeGiB) GB "
                      + "(\(VetroTheme.formatBytes(usage.allocated)) on disk)"
                  )
                  .font(.caption.monospacedDigit())
                  Button("Reveal in Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([
                      manager.store.vmDirectory(for: vm.id)
                    ])
                  }
                  .controlSize(.small)
                }
              }
            }

            LabeledContent("Machine ID") {
              HStack(spacing: 6) {
                Text(vm.id.uuidString)
                  .font(.caption.monospaced())
                  .textSelection(.enabled)
                  .lineLimit(1)
                  .truncationMode(.middle)
                CopyButton(
                  value: vm.id.uuidString,
                  helpText: "Copy machine ID"
                )
              }
            }
          },
          header: {
            Label("Details", systemImage: "info.circle")
          }
        )
      }
      .formStyle(.grouped)

      SheetErrorBanner(message: errorMessage)

      Divider()

      HStack {
        Button("Delete Machine…", role: .destructive) {
          dismiss()
          onRequestDelete(vm)
        }
        Spacer()
        Button("Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save") { saveChanges() }
          .buttonStyle(.borderedProminent)
          .keyboardShortcut(.defaultAction)
          .disabled(
            draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          )
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 12)
    }
    .frame(width: 540, height: 610)
    .task(id: vm.state) {
      currentIPAddress = vm.ipAddress
      guard vm.state == .running || vm.state == .paused else { return }
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { break }
        currentIPAddress = vm.ipAddress
      }
    }
  }

  private func saveChanges() {
    errorMessage = nil
    var toSave = draft
    toSave.isoPath = vm.config.isoPath
    if isActive {
      toSave.cpuCount = vm.config.cpuCount
      toSave.memoryGiB = vm.config.memoryGiB
      toSave.diskSizeGiB = vm.config.diskSizeGiB
      toSave.displayWidth = vm.config.displayWidth
      toSave.displayHeight = vm.config.displayHeight
      toSave.security = vm.config.security
    }
    do {
      try manager.updateVM(toSave)
      dismiss()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func ejectLiveISO() {
    errorMessage = nil
    Task {
      do {
        try await vm.ejectISO()
        draft.isoPath = nil
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }
}
