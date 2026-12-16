import Foundation
import Synchronization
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

  @Test func optInMicrophoneUsesSeparateAudioDevice() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var input = VMConfig.makeDefault(name: "Audio VM")
    input.security.microphoneEnabled = true
    let config = try store.create(input)

    let vzConfig = try buildForTest(config, store: store)
    #expect(vzConfig.audioDevices.count == 2)

    let outputDevice = try #require(
      vzConfig.audioDevices[0] as? VZVirtioSoundDeviceConfiguration
    )
    #expect(outputDevice.streams.count == 1)
    let outputStream = try #require(
      outputDevice.streams.first
        as? VZVirtioSoundDeviceOutputStreamConfiguration
    )
    #expect(outputStream.sink is VZHostAudioOutputStreamSink)

    let inputDevice = try #require(
      vzConfig.audioDevices[1] as? VZVirtioSoundDeviceConfiguration
    )
    #expect(inputDevice.streams.count == 1)
    let inputStream = try #require(
      inputDevice.streams.first as? VZVirtioSoundDeviceInputStreamConfiguration
    )
    #expect(inputStream.source is VZHostAudioInputStreamSource)
  }

  @Test func audioDeviceConfigurationsMatchToggles() throws {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var micOnly = VMConfig.makeDefault(name: "Mic Only VM")
    micOnly.security.audioOutputEnabled = false
    micOnly.security.microphoneEnabled = true
    let micOnlyConfig = try store.create(micOnly)

    let micOnlyVZ = try buildForTest(micOnlyConfig, store: store)
    #expect(micOnlyVZ.audioDevices.count == 1)
    let inputDevice = try #require(
      micOnlyVZ.audioDevices.first as? VZVirtioSoundDeviceConfiguration
    )
    #expect(inputDevice.streams.count == 1)
    let inputStream = try #require(
      inputDevice.streams.first as? VZVirtioSoundDeviceInputStreamConfiguration
    )
    #expect(inputStream.source is VZHostAudioInputStreamSource)

    var silent = VMConfig.makeDefault(name: "Silent VM")
    silent.security.audioOutputEnabled = false
    silent.security.microphoneEnabled = false
    let silentConfig = try store.create(silent)

    let silentVZ = try buildForTest(silentConfig, store: store)
    #expect(silentVZ.audioDevices.isEmpty)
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

  @Test func microphoneAuthorizerDecisions() async throws {
    let requestCount = Mutex(0)
    let bump: @Sendable () -> Void = {
      requestCount.withLock { $0 += 1 }
    }

    // Already authorized succeeds without prompting.
    let authorized = MicrophoneAuthorizer(
      status: { .authorized },
      request: {
        bump()
        return false
      }
    )
    try await authorized.ensureAuthorized(
      vmName: "Ubuntu",
      restoring: false,
      allowPrompt: false
    )
    #expect(requestCount.withLock { $0 } == 0)

    // Undetermined with allowPrompt == false fails fast without prompting.
    let noPrompt = MicrophoneAuthorizer(
      status: { .notDetermined },
      request: {
        bump()
        return true
      }
    )
    do {
      try await noPrompt.ensureAuthorized(
        vmName: "Ubuntu",
        restoring: false,
        allowPrompt: false
      )
      Issue.record("Expected undetermined IPC start to fail fast")
    } catch VetroError.operation(let message) {
      #expect(message.contains("Open Vetro"))
      #expect(!message.contains("force stop"))
    }
    #expect(requestCount.withLock { $0 } == 0)

    // Undetermined prompts once and succeeds when granted.
    let granted = MicrophoneAuthorizer(
      status: { .notDetermined },
      request: {
        bump()
        return true
      }
    )
    try await granted.ensureAuthorized(
      vmName: "Ubuntu",
      restoring: false,
      allowPrompt: true
    )
    #expect(requestCount.withLock { $0 } == 1)

    // Undetermined prompts once and throws when refused.
    let refused = MicrophoneAuthorizer(
      status: { .notDetermined },
      request: {
        bump()
        return false
      }
    )
    do {
      try await refused.ensureAuthorized(
        vmName: "Ubuntu",
        restoring: false,
        allowPrompt: true
      )
      Issue.record("Expected refused microphone prompt to throw")
    } catch VetroError.operation(let message) {
      #expect(message.contains("System Settings"))
      #expect(!message.contains("force stop"))
    }
    #expect(requestCount.withLock { $0 } == 2)

    // Previously denied fails without prompting again; restoring mentions
    // force stop since saved state blocks security edits.
    let denied = MicrophoneAuthorizer(
      status: { .denied },
      request: {
        bump()
        return true
      }
    )
    do {
      try await denied.ensureAuthorized(
        vmName: "Ubuntu",
        restoring: true,
        allowPrompt: true
      )
      Issue.record("Expected denied microphone access to throw")
    } catch VetroError.operation(let message) {
      #expect(message.contains("Microphone"))
      #expect(message.contains("force stop"))
    }
    #expect(requestCount.withLock { $0 } == 2)

    // Restricted fails without prompting and adapts fallback for saved VMs.
    let restricted = MicrophoneAuthorizer(
      status: { .restricted },
      request: {
        bump()
        return true
      }
    )
    do {
      try await restricted.ensureAuthorized(
        vmName: "Ubuntu",
        restoring: true,
        allowPrompt: true
      )
      Issue.record("Expected restricted microphone access to throw")
    } catch VetroError.operation(let message) {
      #expect(message.contains("restricted"))
      #expect(message.contains("force stop"))
    }
    #expect(requestCount.withLock { $0 } == 2)
  }

  @Test
  @MainActor
  func startChecksMicrophoneAccessAndPreservesSavedStateOnDenial() async throws
  {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // With microphone OFF, start() never touches the microphone authorizer.
    let statusCalls = Mutex(0)
    let defaultCfg = try store.create(VMConfig.makeDefault(name: "No Mic VM"))
    let noMicRuntime = VMRuntime(
      config: defaultCfg,
      store: store,
      microphoneAuthorizer: MicrophoneAuthorizer(
        status: {
          statusCalls.withLock { $0 += 1 }
          return .denied
        },
        request: { false }
      )
    )
    do {
      try await noMicRuntime.start()
      Issue.record("Expected unsigned test start to fail validation")
    } catch {
      #expect(statusCalls.withLock { $0 } == 0)
    }

    // With microphone ON and a saved state, denial preserves the saved memory,
    // leaves the VM in .saved, mentions force stop, and releases the VM lock.
    var micInput = VMConfig.makeDefault(name: "Mic Saved VM")
    micInput.security.microphoneEnabled = true
    let micCfg = try store.create(micInput)
    try Data("saved".utf8).write(to: store.savedStateURL(for: micCfg.id))

    let micRuntime = VMRuntime(
      config: micCfg,
      store: store,
      microphoneAuthorizer: MicrophoneAuthorizer(
        status: { .denied },
        request: { false }
      )
    )
    #expect(micRuntime.state == .saved)
    do {
      try await micRuntime.start()
      Issue.record("Expected denied microphone access to block start")
    } catch VetroError.operation(let message) {
      #expect(message.contains("Microphone"))
      #expect(message.contains("force stop"))
    }
    #expect(micRuntime.state == .saved)
    #expect(store.hasSavedState(id: micCfg.id))
    #expect(!VMLock.isLocked(for: store.vmDirectory(for: micCfg.id)))

    // IPC-style start (allowMicrophonePrompt: false) fails fast on
    // .notDetermined without prompting, keeping saved state intact.
    let ipcRequests = Mutex(0)
    let ipcRuntime = VMRuntime(
      config: micCfg,
      store: store,
      microphoneAuthorizer: MicrophoneAuthorizer(
        status: { .notDetermined },
        request: {
          ipcRequests.withLock { $0 += 1 }
          return true
        }
      )
    )
    do {
      try await ipcRuntime.resume(allowMicrophonePrompt: false)
      Issue.record("Expected undetermined IPC resume to fail fast")
    } catch VetroError.operation(let message) {
      #expect(message.contains("Open Vetro"))
      #expect(message.contains("force stop"))
    }
    #expect(ipcRequests.withLock { $0 } == 0)
    #expect(ipcRuntime.state == .saved)
    #expect(store.hasSavedState(id: micCfg.id))
    #expect(!VMLock.isLocked(for: store.vmDirectory(for: micCfg.id)))
  }

  @Test
  @MainActor
  func forceStopWhileAwaitingMicrophonePromptAbortsAndDiscardsSavedState()
    async throws
  {
    let (tempDir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // Resuming a saved VM while the microphone prompt is open and then calling
    // forceStop() discards saved memory, transitions to .stopped, and makes
    // start() throw instead of reporting success.
    var micInput = VMConfig.makeDefault(name: "Cancelled Mic VM")
    micInput.security.microphoneEnabled = true
    let micCfg = try store.create(micInput)
    try Data("saved".utf8).write(to: store.savedStateURL(for: micCfg.id))

    let promptEntered = AsyncStream.makeStream(of: Void.self)
    let promptGate = AsyncStream.makeStream(of: Bool.self)

    let runtime = VMRuntime(
      config: micCfg,
      store: store,
      microphoneAuthorizer: MicrophoneAuthorizer(
        status: { .notDetermined },
        request: {
          promptEntered.continuation.yield()
          for await granted in promptGate.stream {
            return granted
          }
          return false
        }
      )
    )
    #expect(runtime.state == .saved)

    let startTask = Task { @MainActor in
      try await runtime.start()
    }
    for await _ in promptEntered.stream { break }
    #expect(runtime.state == .resuming)

    try await runtime.forceStop()
    #expect(runtime.state == .stopped)
    #expect(!store.hasSavedState(id: micCfg.id))
    #expect(!VMLock.isLocked(for: store.vmDirectory(for: micCfg.id)))

    promptGate.continuation.yield(true)
    promptGate.continuation.finish()
    do {
      try await startTask.value
      Issue.record("Expected aborted start to throw")
    } catch VetroError.operation(let message) {
      #expect(message.contains("stopped before it finished starting"))
    }

    #expect(runtime.state == .stopped)
    #expect(runtime.virtualMachine == nil)
    #expect(!store.hasSavedState(id: micCfg.id))
    #expect(!VMLock.isLocked(for: store.vmDirectory(for: micCfg.id)))
  }
}
