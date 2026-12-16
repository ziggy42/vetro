import Darwin
import Foundation
import Virtualization

/// Builds validated Apple Virtualization configurations for ARM64 Linux VMs.
public enum VZConfigBuilder: Sendable {
  /// VirtioFS mount tag exposed to Linux guests when shared folders are set.
  /// Guests mount via: `sudo mount -t virtiofs vetro /mnt/vetro`.
  public static let sharedFoldersTag = "vetro"

  /// Builds and validates a `VZVirtualMachineConfiguration` for the given VM.
  public static func build(
    for config: VMConfig,
    store: VMStore,
    serialConsole: SerialConsole? = nil
  ) throws -> VZVirtualMachineConfiguration {
    let vzConfig = try buildUnvalidated(
      for: config,
      store: store,
      serialConsole: serialConsole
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
  static func buildUnvalidated(
    for config: VMConfig,
    store: VMStore,
    serialConsole: SerialConsole? = nil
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
    vzConfig.usbControllers = try buildUSBControllers(for: config, store: store)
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

    // Separate output and input virtio-snd devices: Linux PipeWire often binds
    // a combined duplex device to an output-only profile, dropping capture.
    var audioDevices: [VZAudioDeviceConfiguration] = []
    if config.security.audioOutputEnabled {
      let output = VZVirtioSoundDeviceOutputStreamConfiguration()
      output.sink = VZHostAudioOutputStreamSink()
      let device = VZVirtioSoundDeviceConfiguration()
      device.streams = [output]
      audioDevices.append(device)
    }
    if config.security.microphoneEnabled {
      let input = VZVirtioSoundDeviceInputStreamConfiguration()
      input.source = VZHostAudioInputStreamSource()
      let device = VZVirtioSoundDeviceConfiguration()
      device.streams = [input]
      audioDevices.append(device)
    }
    vzConfig.audioDevices = audioDevices

    vzConfig.directorySharingDevices = try buildDirectorySharingDevices(
      for: config,
      store: store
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

  /// A paused machine must come back with the devices it was saved with,
  /// so a missing file can only be put back, or the session given up.
  private static func advice(
    _ fix: String,
    _ config: VMConfig,
    _ store: VMStore
  ) -> String {
    store.hasSavedState(id: config.id)
      ? "Put it back to resume \(config.name), or force stop it to start over."
      : fix
  }

  private static func buildUSBControllers(
    for config: VMConfig,
    store: VMStore
  ) throws -> [VZUSBControllerConfiguration] {
    let controller = VZXHCIControllerConfiguration()
    if let isoPath = config.isoPath {
      guard FileManager.default.fileExists(atPath: isoPath) else {
        throw VetroError.validation(
          "Installer image not found at '\(isoPath)'. "
            + advice(
              "Reconnect the drive, choose another image, or eject it in "
                + "Settings (or run 'vetro set \(config.name) --eject-iso').",
              config,
              store
            )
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
    store: VMStore
  ) throws -> [VZDirectorySharingDeviceConfiguration] {
    guard !config.security.sharedFolders.isEmpty else { return [] }
    var dirs: [String: VZSharedDirectory] = [:]
    for folder in config.security.sharedFolders {
      let tag = try SecurityValidator.validateMountTag(folder.mountTag)
      guard FileManager.default.fileExists(atPath: folder.hostPath) else {
        throw VetroError.validation(
          "Shared folder not found at '\(folder.hostPath)'. "
            + advice(
              "Reconnect the drive or remove it in Settings.",
              config,
              store
            )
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
