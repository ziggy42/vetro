import Darwin
import Foundation
import Virtualization

/// Builds validated Apple Virtualization configurations for ARM64 Linux VMs.
public enum VZConfigBuilder: Sendable {
  /// VirtioFS mount tag exposed to Linux guests when shared folders are set.
  /// Guests mount via: `sudo mount -t virtiofs vetro /mnt/vetro`.
  public static let sharedFoldersTag = "vetro"

  /// Builds and validates a `VZVirtualMachineConfiguration` for the given VM.
  /// `resuming` marks a machine saved to disk: its devices can't change, so
  /// a missing file must be put back rather than removed.
  public static func build(
    for config: VMConfig,
    store: VMStore,
    serialConsole: SerialConsole? = nil,
    resuming: Bool = false
  ) throws -> VZVirtualMachineConfiguration {
    let vzConfig = try buildUnvalidated(
      for: config,
      store: store,
      serialConsole: serialConsole,
      resuming: resuming
    )
    do {
      try vzConfig.validate()
    } catch {
      throw VetroError.operation(
        "VM configuration validation failed: \(error.localizedDescription)"
      )
    }
    return vzConfig
  }

  /// Builds a `VZVirtualMachineConfiguration` after running all Vetro security
  /// and path validations, without invoking `vzConfig.validate()`.
  public static func buildUnvalidated(
    for config: VMConfig,
    store: VMStore,
    serialConsole: SerialConsole? = nil,
    resuming: Bool = false
  ) throws -> VZVirtualMachineConfiguration {
    // Re-validate immediately before boot to close TOCTOU gaps.
    try SecurityValidator.validateConfig(config, validateISO: false)

    let vzConfig = VZVirtualMachineConfiguration()
    vzConfig.cpuCount = config.cpuCount
    vzConfig.memorySize = UInt64(config.memoryGiB) * bytesPerGiB

    let platform = VZGenericPlatformConfiguration()
    platform.machineIdentifier =
      config.machineIdentifierData.flatMap {
        VZGenericMachineIdentifier(dataRepresentation: $0)
      } ?? VZGenericMachineIdentifier()
    vzConfig.platform = platform

    vzConfig.bootLoader = try buildBootLoader(for: config, store: store)

    let graphics = VZVirtioGraphicsDeviceConfiguration()
    graphics.scanouts = [
      VZVirtioGraphicsScanoutConfiguration(
        widthInPixels: config.displayWidth,
        heightInPixels: config.displayHeight
      )
    ]
    vzConfig.graphicsDevices = [graphics]
    vzConfig.keyboards = [VZUSBKeyboardConfiguration()]
    vzConfig.pointingDevices = [
      VZUSBScreenCoordinatePointingDeviceConfiguration()
    ]
    vzConfig.usbControllers = try buildUSBControllers(
      for: config,
      resuming: resuming
    )
    vzConfig.storageDevices = try buildStorageDevices(for: config, store: store)
    vzConfig.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

    if config.security.networkMode == .nat {
      let net = VZVirtioNetworkDeviceConfiguration()
      net.attachment = VZNATNetworkDeviceAttachment()
      if let mac = config.macAddress {
        net.macAddress = try SecurityValidator.validateMACAddress(mac)
      }
      vzConfig.networkDevices = [net]
    } else {
      vzConfig.networkDevices = []
    }

    var streams: [VZVirtioSoundDeviceStreamConfiguration] = []
    if config.security.audioOutputEnabled {
      let out = VZVirtioSoundDeviceOutputStreamConfiguration()
      out.sink = VZHostAudioOutputStreamSink()
      streams.append(out)
    }
    if config.security.microphoneEnabled {
      let mic = VZVirtioSoundDeviceInputStreamConfiguration()
      mic.source = VZHostAudioInputStreamSource()
      streams.append(mic)
    }
    if !streams.isEmpty {
      let sound = VZVirtioSoundDeviceConfiguration()
      sound.streams = streams
      vzConfig.audioDevices = [sound]
    }

    vzConfig.directorySharingDevices = try buildDirectorySharingDevices(
      for: config,
      resuming: resuming
    )

    if config.security.clipboardSharing {
      let spice = VZSpiceAgentPortAttachment()
      spice.sharesClipboard = true
      let port = VZVirtioConsolePortConfiguration()
      port.name = VZSpiceAgentPortAttachment.spiceAgentPortName
      port.isConsole = false
      port.attachment = spice
      let console = VZVirtioConsoleDeviceConfiguration()
      console.ports[0] = port
      vzConfig.consoleDevices = [console]
    }

    if let serialConsole {
      vzConfig.serialPorts = [serialConsole.makeSerialPortConfiguration()]
    }
    return vzConfig
  }

  // MARK: - Device Builders

  private static func buildBootLoader(
    for config: VMConfig,
    store: VMStore
  ) throws -> VZEFIBootLoader {
    let nvramURL = store.nvramURL(for: config.id)
    let variableStore: VZEFIVariableStore
    do {
      if FileManager.default.fileExists(atPath: nvramURL.path) {
        variableStore = VZEFIVariableStore(url: nvramURL)
      } else {
        variableStore = try VZEFIVariableStore(
          creatingVariableStoreAt: nvramURL)
      }
      var info = stat()
      try POSIXIO.check(
        lstat(nvramURL.path, &info) == 0, "stat EFI variable store")
      guard (info.st_mode & S_IFMT) == S_IFREG else {
        throw VetroError.operation("refusing non-regular EFI variable store")
      }
      try POSIXIO.check(
        chmod(nvramURL.path, S_IRUSR | S_IWUSR) == 0,
        "chmod 0600 EFI variable store"
      )
    } catch let error as VetroError {
      throw error
    } catch {
      throw VetroError.operation(
        "failed to create EFI variable store: \(error.localizedDescription)"
      )
    }
    let bootLoader = VZEFIBootLoader()
    bootLoader.variableStore = variableStore
    return bootLoader
  }

  /// Advice for a missing file a machine was saved with: it can only be
  /// put back, or the saved session given up.
  private static func putBackHint(_ config: VMConfig) -> String {
    "Put it back to resume \(config.name) where it left off, or force stop "
      + "\(config.name) to start over."
  }

  private static func buildUSBControllers(
    for config: VMConfig,
    resuming: Bool
  ) throws -> [VZUSBControllerConfiguration] {
    let controller = VZXHCIControllerConfiguration()
    if let isoPath = config.isoPath {
      guard FileManager.default.fileExists(atPath: isoPath) else {
        throw VetroError.validation(
          "Installer image not found at '\(isoPath)'. "
            + (resuming
              ? putBackHint(config)
              : "Reconnect the drive, choose another image, or eject it in "
                + "Settings (or run 'vetro set \(config.name) --eject-iso').")
        )
      }
      let isoURL = try SecurityValidator.validateISOPath(isoPath)
      do {
        let attachment = try VZDiskImageStorageDeviceAttachment(
          url: isoURL,
          readOnly: true
        )
        controller.usbDevices = [
          VZUSBMassStorageDeviceConfiguration(attachment: attachment)
        ]
      } catch {
        throw VetroError.validation(
          "failed to attach ISO: \(error.localizedDescription)"
        )
      }
    }
    return [controller]
  }

  private static func buildStorageDevices(
    for config: VMConfig,
    store: VMStore
  ) throws -> [VZStorageDeviceConfiguration] {
    let diskURL = store.diskURL(for: config.id)
    guard FileManager.default.fileExists(atPath: diskURL.path) else {
      throw VetroError.operation("disk image missing at \(diskURL.path)")
    }
    do {
      let attachment = try VZDiskImageStorageDeviceAttachment(
        url: diskURL,
        readOnly: false
      )
      return [VZVirtioBlockDeviceConfiguration(attachment: attachment)]
    } catch {
      throw VetroError.operation(
        "failed to attach VM disk: \(error.localizedDescription)"
      )
    }
  }

  private static func buildDirectorySharingDevices(
    for config: VMConfig,
    resuming: Bool
  ) throws -> [VZDirectorySharingDeviceConfiguration] {
    guard !config.security.sharedFolders.isEmpty else { return [] }
    var dirs: [String: VZSharedDirectory] = [:]
    for folder in config.security.sharedFolders {
      let tag = try SecurityValidator.validateMountTag(folder.mountTag)
      guard FileManager.default.fileExists(atPath: folder.hostPath) else {
        throw VetroError.validation(
          "Shared folder not found at '\(folder.hostPath)'. "
            + (resuming
              ? putBackHint(config)
              : "Reconnect the drive or remove it in Settings.")
        )
      }
      let url = try SecurityValidator.validateSharedFolderPath(folder.hostPath)
      dirs[tag] = VZSharedDirectory(url: url, readOnly: folder.readOnly)
    }
    let device = VZVirtioFileSystemDeviceConfiguration(
      tag: Self.sharedFoldersTag
    )
    device.share = VZMultipleDirectoryShare(directories: dirs)
    return [device]
  }
}
