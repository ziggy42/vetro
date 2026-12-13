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
  @State private var diskUsage: (logical: Int64, allocated: Int64)?
  @State private var isISOMissing = false
  @State private var showISOImporter = false
  @State private var errorMessage: String?

  private var isLocked: Bool {
    vm.isBusy
  }

  private var isLockedExternally: Bool {
    vm.isLockedExternally && !vm.state.isActive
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
  }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          MachineIdentityRow(
            emoji: $draft.emoji,
            name: $draft.name,
            status: vm.state,
            isLockedExternally: isLockedExternally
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
          disabled: isLocked
        )

        SharingSectionView(security: $draft.security, disabled: isLocked)

        NetworkSectionView(security: $draft.security, disabled: isLocked)

        SoundSectionView(security: $draft.security, disabled: isLocked)

        Section(
          content: {
            if let ip = vm.ipAddress {
              LabeledContent("IP Address") {
                HStack(spacing: 6) {
                  Text(ip)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                  CopyButton(value: ip, helpText: "Copy IP address")
                }
              }
            }

            installerImageRow

            if let usage = diskUsage {
              LabeledContent("Storage") {
                HStack(spacing: 8) {
                  Text(
                    "\(vm.config.diskSizeGiB) GB "
                      + "(\(VetroTheme.formatBytes(usage.allocated)) on disk)"
                  )
                  .font(.caption.monospacedDigit())
                  Button("Show in Finder", systemImage: "folder") {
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
            Text("Details")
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
        .foregroundStyle(.red)
        .disabled(isLockedExternally)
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
    .frame(width: 480, height: 640)
    .fileImporter(
      isPresented: $showISOImporter,
      allowedContentTypes: VetroTheme.installerImageTypes
    ) { result in
      handleISOSelection(result)
    }
    .task {
      vm.refreshExternalLockState()
      diskUsage = vm.diskUsageBytes()
    }
    .task(id: draft.isoPath) {
      if let path = draft.isoPath, !path.isEmpty {
        isISOMissing = !FileManager.default.fileExists(atPath: path)
      } else {
        isISOMissing = false
      }
    }
    .task(id: vm.state) {
      await vm.refreshIPAddress()
      guard vm.state == .running || vm.state == .paused else { return }
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { break }
        await vm.refreshIPAddress()
      }
    }
  }

  @ViewBuilder
  private var installerImageRow: some View {
    if isLocked {
      if let isoName = vm.attachedISOName {
        LabeledContent("Installer Image") {
          HStack(spacing: 8) {
            Text(isoName)
              .font(.caption)
              .lineLimit(1)
              .truncationMode(.middle)
            if !isLockedExternally {
              Button("Eject") { ejectLiveISO() }
                .controlSize(.small)
            }
          }
        }
      }
    } else {
      LabeledContent("Installer Image") {
        HStack(spacing: 8) {
          if let path = draft.isoPath, !path.isEmpty {
            Text(URL(fileURLWithPath: path).lastPathComponent)
              .font(.caption)
              .lineLimit(1)
              .truncationMode(.middle)
            if isISOMissing {
              Text("(missing)")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize()
            }
            Button("Change…") {
              errorMessage = nil
              showISOImporter = true
            }
            .controlSize(.small)
            Button("Eject") {
              draft.isoPath = nil
              errorMessage = nil
            }
            .controlSize(.small)
          } else {
            Text("None")
              .font(.caption)
              .foregroundStyle(.secondary)
            Button("Choose…") {
              errorMessage = nil
              showISOImporter = true
            }
            .controlSize(.small)
          }
        }
      }
    }
  }

  private func handleISOSelection(_ result: Result<URL, Error>) {
    errorMessage = nil
    do {
      let url = try result.get()
      let validated = try SecurityValidator.validateISOPath(url.path)
      draft.isoPath = validated.path
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func saveChanges() {
    errorMessage = nil
    vm.refreshExternalLockState()
    var toSave = isLocked ? vm.config : draft
    if isLocked {
      toSave.name = draft.name
      toSave.emoji = draft.emoji
    }
    toSave.createdAt = vm.config.createdAt
    toSave.lastStartedAt = vm.config.lastStartedAt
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
