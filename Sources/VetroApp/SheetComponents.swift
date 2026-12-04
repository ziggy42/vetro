import AppKit
import SwiftUI
import VetroCore

/// Shared inline copy button with brief green checkmark feedback.
struct CopyButton: View {
  let value: String
  let helpText: String
  var showCopiedLabel: Bool = false

  @State private var copied = false

  var body: some View {
    Button(action: copyValue) {
      HStack(spacing: 3) {
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .font(.system(size: 11, weight: .medium))
        if copied && showCopiedLabel {
          Text("Copied")
            .font(.caption2.weight(.medium))
        }
      }
      .foregroundStyle(copied ? Color.green : Color.secondary)
      .frame(minWidth: 20, minHeight: 20)
    }
    .buttonStyle(.plain)
    .help(copied ? "Copied" : helpText)
  }

  private func copyValue() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
    copied = true
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(1.8))
      copied = false
    }
  }
}

/// Shared error banner pinned above sheet footers when validation fails.
struct SheetErrorBanner: View {
  let message: String?

  var body: some View {
    if let message {
      HStack(spacing: 6) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.red)
        Text(message)
          .font(.caption)
          .foregroundStyle(.red)
        Spacer()
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 8)
      .background(Color.red.opacity(0.08))
    }
  }
}

/// Shared Emoji picker + Machine Name header row for New Machine and Settings.
struct MachineIdentityRow: View {
  @Binding var emoji: String
  @Binding var name: String
  var status: VMState? = nil

  var body: some View {
    HStack(alignment: .center, spacing: 14) {
      EmojiPickerButton(emoji: $emoji, size: 48)
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text("Machine Name")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
          if let status {
            Spacer()
            StatusCapsule(state: status)
          }
        }
        TextField("Ubuntu Desktop", text: $name)
          .labelsHidden()
          .textFieldStyle(.roundedBorder)
      }
    }
  }
}

/// Interactive emoji badge button with a curated icon picker popover.
struct EmojiPickerButton: View {
  @Binding var emoji: String
  var size: CGFloat = 48

  @State private var isPresented = false
  @State private var customInput = ""
  @State private var validationError: String?

  var body: some View {
    Button(action: { isPresented.toggle() }) {
      Text(emoji)
        .font(.system(size: size * 0.54))
        .frame(width: size, height: size)
        .background(
          .quaternary.opacity(0.6),
          in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }
    .buttonStyle(.plain)
    .help("Choose machine icon")
    .popover(isPresented: $isPresented, arrowEdge: .bottom) {
      VStack(alignment: .leading, spacing: 12) {
        Text("Choose Icon")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.secondary)

        LazyVGrid(
          columns: Array(repeating: GridItem(.fixed(36), spacing: 6), count: 6),
          spacing: 6
        ) {
          ForEach(VetroTheme.curatedEmojis, id: \.self) { candidate in
            Button(action: {
              emoji = candidate
              validationError = nil
              isPresented = false
            }) {
              Text(candidate)
                .font(.system(size: 20))
                .frame(width: 34, height: 34)
                .background(
                  emoji == candidate
                    ? Color.accentColor.opacity(0.22)
                    : Color.clear,
                  in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
            .buttonStyle(.plain)
          }
        }

        Divider()

        HStack(spacing: 8) {
          TextField("Custom emoji", text: $customInput)
            .textFieldStyle(.roundedBorder)
            .frame(width: 140)
            .onSubmit { applyCustomEmoji() }
          Button("Set") { applyCustomEmoji() }
            .disabled(
              customInput.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
            )
        }

        if let error = validationError {
          Text(error)
            .font(.caption)
            .foregroundStyle(.red)
        }
      }
      .padding(14)
      .frame(width: 266)
    }
  }

  private func applyCustomEmoji() {
    do {
      emoji = try SecurityValidator.validateEmoji(customInput)
      customInput = ""
      validationError = nil
      isPresented = false
    } catch {
      validationError = error.localizedDescription
    }
  }
}

/// Native macOS grouped Form section for Hardware pop-up menus.
struct HardwareSectionView: View {
  let host: HostResources
  @Binding var cpuCount: Int
  @Binding var memoryGiB: Int
  @Binding var diskSizeGiB: Int
  var minDiskGiB: Int = 20
  var disabled: Bool = false

  private var cpuOptions: [Int] {
    let presets = [1, 2] + Array(stride(from: 4, through: host.maxCPUs, by: 2))
    let valid = presets.filter { $0 >= host.minCPUs && $0 <= host.maxCPUs }
    return Set(valid + [host.maxCPUs, cpuCount]).sorted()
  }

  private var memoryOptions: [Int] {
    let tiers = [2, 4, 6, 8, 12, 16, 24, 32, 48, 64, 96, 128]
    let valid = tiers.filter {
      $0 >= host.minMemoryGiB && $0 <= host.maxMemoryGiB
    }
    return Set(valid + [host.maxMemoryGiB, memoryGiB]).sorted()
  }

  private var diskOptions: [Int] {
    let lower = max(SecurityValidator.minDiskSizeGiB, minDiskGiB)
    let tiers = [20, 32, 40, 64, 128, 256, 512].filter {
      $0 >= lower && $0 <= SecurityValidator.maxDiskSizeGiB
    }
    return Set(tiers + [diskSizeGiB]).sorted()
  }

  var body: some View {
    Section(
      content: {
        Picker("CPU Cores", selection: $cpuCount) {
          ForEach(cpuOptions, id: \.self) { count in
            let base = count == 1 ? "1 core" : "\(count) cores"
            Text(count == host.maxCPUs ? "\(base) (Max)" : base).tag(count)
          }
        }
        .pickerStyle(.menu)

        Picker("Memory", selection: $memoryGiB) {
          ForEach(memoryOptions, id: \.self) { gb in
            Text("\(gb) GB").tag(gb)
          }
        }
        .pickerStyle(.menu)

        Picker("Disk Size (virtual)", selection: $diskSizeGiB) {
          ForEach(diskOptions, id: \.self) { gb in
            Text("\(gb) GB").tag(gb)
          }
        }
        .pickerStyle(.menu)
      },
      header: {
        Label("Hardware", systemImage: "cpu")
      }
    )
    .disabled(disabled)
  }
}

/// Native macOS grouped Form section for Security & host-guest sharing.
struct SecuritySectionView: View {
  @Binding var security: VMSecurityConfig
  var disabled: Bool = false

  @State private var folderError: String?

  var body: some View {
    Section(
      content: {
        Toggle(isOn: $security.clipboardSharing) {
          Text("Clipboard Sharing")
          if security.clipboardSharing {
            Text("Requires spice-vdagent installed inside the machine.")
          }
        }

        sharedFoldersContent

        LabeledContent(
          content: {
            Picker("Network", selection: $security.networkMode) {
              ForEach(NetworkMode.allCases, id: \.self) { mode in
                Text(mode.shortLabel).tag(mode)
              }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 170)
          },
          label: {
            Text("Network")
            Text(
              security.networkMode.isIsolated
                ? "No network interface attached."
                : "Shares your Mac's internet connection via NAT."
            )
          }
        )

        Toggle("Audio Output", isOn: $security.audioOutputEnabled)
        Toggle("Microphone Input", isOn: $security.microphoneEnabled)
      },
      header: {
        Label("Security", systemImage: "lock.shield")
      },
      footer: {
        if let folderError {
          Label(folderError, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
        }
      }
    )
    .disabled(disabled)
  }

  @ViewBuilder
  private var sharedFoldersContent: some View {
    LabeledContent("Shared Folders") {
      Button(action: addSharedFolder) {
        Image(systemName: "plus")
          .font(.system(size: 12, weight: .semibold))
          .frame(width: 24, height: 24)
          .background(Color.primary.opacity(0.06), in: Circle())
      }
      .buttonStyle(.plain)
      .help("Add shared folder")
    }

    ForEach($security.sharedFolders) { $folder in
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
          Image(systemName: "folder.fill")
            .foregroundStyle(folder.readOnly ? Color.secondary : Color.orange)
          VStack(alignment: .leading, spacing: 1) {
            Text(URL(fileURLWithPath: folder.hostPath).lastPathComponent)
              .font(.callout.weight(.medium))
              .lineLimit(1)
            Text(folder.hostPath)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          Spacer()
          Text(folder.mountTag)
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.06), in: Capsule())

          Toggle("Read-Only", isOn: $folder.readOnly)
            .toggleStyle(.checkbox)
            .controlSize(.small)

          Button(action: {
            security.sharedFolders.removeAll { $0.id == folder.id }
            folderError = nil
          }) {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .help("Remove shared folder")
        }

        if !folder.readOnly {
          Text("Warning: Guest can modify or delete files in this folder.")
            .font(.caption2)
            .foregroundStyle(.orange)
            .padding(.leading, 22)
        }
      }
    }

    if !security.sharedFolders.isEmpty {
      let mountCmd =
        "sudo mkdir -p /mnt/vetro && sudo mount -t virtiofs "
        + "\(VZConfigBuilder.sharedFoldersTag) /mnt/vetro"
      VStack(alignment: .leading, spacing: 4) {
        Text("Run inside the machine:")
          .font(.caption)
          .foregroundStyle(.secondary)
        HStack(spacing: 8) {
          Text(mountCmd)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer(minLength: 6)
          CopyButton(
            value: mountCmd,
            helpText: "Copy command",
            showCopiedLabel: true
          )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
          Color.primary.opacity(0.045),
          in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
      }
    }
  }

  private func addSharedFolder() {
    folderError = nil
    guard
      let url = VetroTheme.pickPath(
        title: "Select Folder to Share",
        prompt: "Share Folder",
        directories: true
      )
    else {
      return
    }
    do {
      let canonical = try SecurityValidator.validateSharedFolderPath(url.path)
      let tag = try uniqueMountTag(for: canonical)
      security.sharedFolders.append(
        SharedFolderConfig(hostPath: canonical.path, mountTag: tag)
      )
    } catch {
      folderError = error.localizedDescription
    }
  }

  private func uniqueMountTag(for url: URL) throws -> String {
    let filtered = url.lastPathComponent.filter {
      $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
    }
    var base = filtered.isEmpty ? "share" : filtered
    if let first = base.first, !(first.isLetter || first.isNumber) {
      base = "s" + base
    }
    base = String(base.prefix(32))

    let existing = Set(security.sharedFolders.map { $0.mountTag.lowercased() })
    if !existing.contains(base.lowercased()) {
      return try SecurityValidator.validateMountTag(base)
    }
    for suffix in 2... {
      let tail = "-\(suffix)"
      let candidate = String(base.prefix(max(1, 32 - tail.count))) + tail
      if !existing.contains(candidate.lowercased()) {
        return try SecurityValidator.validateMountTag(candidate)
      }
    }
    return try SecurityValidator.validateMountTag("share")
  }
}
