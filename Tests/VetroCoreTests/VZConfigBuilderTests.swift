import Foundation
import Testing
import Virtualization

@testable import VetroCore

@Suite("VZConfigBuilder & VMManager")
struct VZConfigBuilderTests {
  private func makeTempStore() -> (URL, VMStore) {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-vz-test-\(UUID().uuidString)")
    return (tempDir, VMStore(baseDirectory: tempDir))
  }

  private func buildForTest(
    _ config: VMConfig,
    store: VMStore
  ) throws -> VZVirtualMachineConfiguration {
    let vzConfig = try VZConfigBuilder.buildUnvalidated(
      for: config,
      store: store
    )
    // Run Virtualization.framework's validator too; ignore only the missing
    // entitlement error when executed under unsigned swiftpm-testing-helper.
    do {
      try vzConfig.validate()
    } catch {
      let msg = error.localizedDescription
      if !msg.contains("com.apple.security.virtualization") {
        throw error
      }
    }
    return vzConfig
  }

  @Test func defaultConfigBuildsValidatesAndEnforcesSecureDefaults() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let config = try store.create(VMConfig.makeDefault(name: "Secure Linux"))
    let vzConfig = try buildForTest(config, store: store)

    #expect(vzConfig.cpuCount == config.cpuCount)
    #expect(vzConfig.memorySize == UInt64(config.memoryGiB) * 1_073_741_824)
    #expect(config.displayWidth == 1_680)
    #expect(config.displayHeight == 1_050)
    #expect(vzConfig.platform is VZGenericPlatformConfiguration)
    #expect(vzConfig.bootLoader is VZEFIBootLoader)
    #expect(vzConfig.graphicsDevices.count == 1)
    #expect(vzConfig.keyboards.count == 1)
    #expect(vzConfig.pointingDevices.count == 1)
    #expect(vzConfig.usbControllers.count == 1)
    #expect(vzConfig.storageDevices.count == 1)
    #expect(vzConfig.entropyDevices.count == 1)
    #expect(vzConfig.memoryBalloonDevices.isEmpty)

    // Network defaults to NAT (1 device).
    #expect(vzConfig.networkDevices.count == 1)

    // Clipboard OFF by default -> zero console / Spice agent devices.
    #expect(vzConfig.consoleDevices.isEmpty)

    // Shared folders OFF by default -> zero VirtioFS devices.
    #expect(vzConfig.directorySharingDevices.isEmpty)

    // Audio output ON, microphone OFF by default -> only output stream.
    let sound = try #require(
      vzConfig.audioDevices.first as? VZVirtioSoundDeviceConfiguration
    )
    #expect(sound.streams.count == 1)
    #expect(sound.streams.first is VZVirtioSoundDeviceOutputStreamConfiguration)

    // EFI NVRAM variable store created with 0600 permissions.
    let nvramPath = store.nvramURL(for: config.id).path
    #expect(FileManager.default.fileExists(atPath: nvramPath))
    let attrs = try FileManager.default.attributesOfItem(atPath: nvramPath)
    #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
  }

  @Test func isolatedNetworkHasNoNetworkDevices() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Airgap Box")
    input.security.networkMode = .none
    let config = try store.create(input)

    let vzConfig = try buildForTest(config, store: store)
    #expect(vzConfig.networkDevices.isEmpty)
  }

  @Test func optInClipboardAttachesSpiceAgent() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Clipboard VM")
    input.security.clipboardSharing = true
    let config = try store.create(input)

    let vzConfig = try buildForTest(config, store: store)
    #expect(vzConfig.consoleDevices.count == 1)

    let console = try #require(
      vzConfig.consoleDevices.first as? VZVirtioConsoleDeviceConfiguration
    )
    let port = try #require(console.ports[0])
    #expect(!port.isConsole)
    #expect(port.name == VZSpiceAgentPortAttachment.spiceAgentPortName)

    let attachment = try #require(
      port.attachment as? VZSpiceAgentPortAttachment
    )
    #expect(attachment.sharesClipboard)
  }

  @Test func optInMicrophoneAddsInputStream() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Audio VM")
    input.security.microphoneEnabled = true
    let config = try store.create(input)

    let vzConfig = try buildForTest(config, store: store)
    let sound = try #require(
      vzConfig.audioDevices.first as? VZVirtioSoundDeviceConfiguration
    )
    #expect(sound.streams.count == 2)
    #expect(
      sound.streams.contains {
        $0 is VZVirtioSoundDeviceInputStreamConfiguration
      }
    )
  }

  @Test func optInSharedFolderAttachesVirtioFSReadOnly() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let shareDir = tempDir.appendingPathComponent("shared-data")
    try FileManager.default.createDirectory(
      at: shareDir,
      withIntermediateDirectories: true
    )

    var input = VMConfig.makeDefault(name: "Shared VM")
    input.security.sharedFolders = [
      SharedFolderConfig(hostPath: shareDir.path, mountTag: "docs")
    ]
    let config = try store.create(input)

    let vzConfig = try buildForTest(config, store: store)
    #expect(vzConfig.directorySharingDevices.count == 1)

    let fsDevice = try #require(
      vzConfig.directorySharingDevices.first
        as? VZVirtioFileSystemDeviceConfiguration
    )
    #expect(fsDevice.tag == VZConfigBuilder.sharedFoldersTag)

    let share = try #require(fsDevice.share as? VZMultipleDirectoryShare)
    let docsDir = try #require(share.directories["docs"])
    #expect(docsDir.isReadOnly)
  }

  @Test func attachedISOAddsReadOnlyUSBMassStorage() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try store.ensureDirectories()
    let isoURL = tempDir.appendingPathComponent("installer.iso")
    try Data(repeating: 0, count: 4_096).write(to: isoURL)

    var input = VMConfig.makeDefault(name: "Installer VM", isoPath: isoURL.path)
    input.diskSizeGiB = 10
    let config = try store.create(input)

    let vzConfig = try buildForTest(config, store: store)
    #expect(vzConfig.storageDevices.count == 1)
    let xhci = try #require(
      vzConfig.usbControllers.first as? VZXHCIControllerConfiguration
    )
    #expect(xhci.usbDevices.count == 1)
    #expect(xhci.usbDevices.first is VZUSBMassStorageDeviceConfiguration)
  }

  @Test
  @MainActor
  func vmManagerCreateUpdateAndDelete() async throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let manager = VMManager(store: store)
    #expect(manager.vms.isEmpty)

    let runtime = try manager.createVM(
      VMConfig.makeDefault(name: "Firefox Sandbox", emoji: "🦊")
    )
    #expect(manager.vms.count == 1)
    #expect(runtime.state == .stopped)

    var updated = runtime.config
    updated.name = "Firefox Isolated"
    updated.security.networkMode = .none
    try manager.updateVM(updated)
    #expect(manager.vm(for: runtime.id)?.config.name == "Firefox Isolated")

    try await manager.deleteVM(id: runtime.id)
    #expect(manager.vms.isEmpty)
  }

  @Test func serialConsoleAttachesWithoutAddingSpiceAgent() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let config = try store.create(VMConfig.makeDefault(name: "Serial VM"))
    let console = try SerialConsole()
    defer { console.close() }

    let vzConfig = try VZConfigBuilder.buildUnvalidated(
      for: config,
      store: store,
      serialConsole: console
    )
    #expect(vzConfig.serialPorts.count == 1)
    #expect(
      vzConfig.serialPorts.first
        is VZVirtioConsoleDeviceSerialPortConfiguration
    )
    // Clipboard still OFF -> no Spice agent console device attached.
    #expect(vzConfig.consoleDevices.isEmpty)
  }

  @Test func headlessConfigOmitsGraphicsKeyboardAndPointingDevices() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let config = try store.create(VMConfig.makeDefault(name: "Server VM"))
    let console = try SerialConsole()
    defer { console.close() }

    let vzConfig = try VZConfigBuilder.buildUnvalidated(
      for: config,
      store: store,
      serialConsole: console,
      headless: true
    )
    #expect(vzConfig.graphicsDevices.isEmpty)
    #expect(vzConfig.keyboards.isEmpty)
    #expect(vzConfig.pointingDevices.isEmpty)
    #expect(vzConfig.serialPorts.count == 1)
    #expect(vzConfig.storageDevices.count == 1)
    #expect(vzConfig.networkDevices.count == 1)
  }

  @Test func missingISOThrowsActionableErrorAtBuildTime() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try store.ensureDirectories()
    let isoURL = tempDir.appendingPathComponent("gone.iso")
    try Data(repeating: 0, count: 128).write(to: isoURL)

    let config = try store.create(
      VMConfig.makeDefault(name: "PostInstall VM", isoPath: isoURL.path)
    )
    try FileManager.default.removeItem(at: isoURL)

    do {
      _ = try buildForTest(config, store: store)
      Issue.record("Expected missing ISO to throw validation error")
    } catch VetroError.validation(let message) {
      #expect(message.contains("Installer image not found"))
      #expect(message.contains("--eject-iso"))
    }
  }

  @Test
  @MainActor
  func pausedVMCanForceStopAndStopGracefullyAttemptsResumeFirst() async throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let cfg = try store.create(VMConfig.makeDefault(name: "Paused Box"))
    let runtime = VMRuntime(config: cfg, store: store)

    // Calling stopGracefully on a paused VM attempts resume first (failing
    // with "VM must be paused" only if not paused, or missing VZ instance).
    runtime.setStateForTesting(.paused)
    do {
      try await runtime.stopGracefully()
      Issue.record("Expected stopGracefully without VZVirtualMachine to fail")
    } catch VetroError.operation(let message) {
      #expect(message.contains("paused"))
    }

    // forceStop cleanly transitions a paused runtime back to stopped.
    runtime.setStateForTesting(.paused)
    try await runtime.forceStop()
    #expect(runtime.state == .stopped)
  }
}
