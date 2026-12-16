import AVFoundation
import Darwin
import Foundation
import Observation
import Virtualization

internal enum MicrophoneAccessStatus: Sendable, Equatable {
  case authorized
  case notDetermined
  case denied
  case restricted
}

internal struct MicrophoneAuthorizer: Sendable {
  var status: @Sendable () -> MicrophoneAccessStatus
  var request: @Sendable () async -> Bool

  static let live = MicrophoneAuthorizer(
    status: {
      switch AVCaptureDevice.authorizationStatus(for: .audio) {
      case .authorized: .authorized
      case .notDetermined: .notDetermined
      case .denied: .denied
      case .restricted: .restricted
      @unknown default: .denied
      }
    },
    request: {
      await AVCaptureDevice.requestAccess(for: .audio)
    }
  )

  func ensureAuthorized(
    vmName: String,
    restoring: Bool,
    allowPrompt: Bool
  ) async throws {
    let fallback =
      restoring
      ? "force stop \(vmName) and disable Microphone in machine Settings"
      : "disable Microphone in machine Settings"
    switch status() {
    case .authorized:
      return
    case .notDetermined:
      guard allowPrompt else {
        throw VetroError.operation(
          "Microphone access has not been granted yet. Open Vetro and start "
            + "\(vmName) to allow microphone access, or \(fallback)."
        )
      }
      if await request() { return }
      throw Self.deniedError(fallback: fallback)
    case .denied:
      throw Self.deniedError(fallback: fallback)
    case .restricted:
      throw VetroError.operation(
        "Microphone access is restricted on this Mac. "
          + "To start without it, \(fallback)."
      )
    }
  }

  private static func deniedError(fallback: String) -> VetroError {
    VetroError.operation(
      "Microphone access was denied. Enable Vetro in "
        + "System Settings → Privacy & Security → Microphone "
        + "(after updating Vetro, toggle it off and on again), "
        + "or \(fallback)."
    )
  }
}

/// Observable lifecycle controller for a single virtual machine.
@MainActor
@Observable
public final class VMRuntime: NSObject, Identifiable {
  public let id: UUID
  public private(set) var config: VMConfig
  public private(set) var state: VMState = .stopped
  public private(set) var isShutdownRequested: Bool = false
  public private(set) var lastError: String?
  public private(set) var virtualMachine: VZVirtualMachine?
  public private(set) var serialConsole: SerialConsole?
  public private(set) var ipAddress: String?
  /// Whether the live machine's devices allow saving it to disk.
  public private(set) var canSaveState: Bool = false

  private let store: VMStore
  private let microphoneAuthorizer: MicrophoneAuthorizer
  @ObservationIgnored private var shutdownHintTask: Task<Void, Never>?
  @ObservationIgnored private var vmLock: VMLock?
  @ObservationIgnored private var ipRefreshTask: Task<Void, Never>?
  /// `save()` is writing memory to disk; it alone may tear the VM down.
  @ObservationIgnored private var isSaving = false
  /// Set by `forceStop()` while `save()` runs: the save must not stick.
  @ObservationIgnored private var saveCancelled = false
  @ObservationIgnored private var inactiveWaiters:
    [UUID: CheckedContinuation<Void, Never>] = [:]

  public var attachedISOName: String? {
    config.isoPath.map { URL(fileURLWithPath: $0).lastPathComponent }
  }

  /// `true` while the guest OS is booted (running or paused).
  public var isGuestUp: Bool { state == .running || state == .paused }

  public func refreshIPAddress() async {
    await Self.refreshIPAddresses([self])
  }

  /// Refreshes guest IPs for `vms` with one leases read and at most one ARP
  /// dump in total, rather than one of each per machine.
  public static func refreshIPAddresses(_ vms: [VMRuntime]) async {
    var pending: [(vm: VMRuntime, instance: VZVirtualMachine?, mac: String)] =
      []
    for vm in vms {
      if vm.isGuestUp, vm.config.security.networkMode == .nat,
        let mac = vm.config.macAddress
      {
        pending.append((vm, vm.virtualMachine, mac))
      } else {
        vm.ipAddress = nil
      }
    }
    guard !pending.isEmpty else { return }
    let macs = pending.map(\.mac)
    let resolved = await Task.detached(priority: .utility) {
      DHCPResolver.ipAddresses(forMACs: macs)
    }.value
    for (vm, instance, mac) in pending
    where vm.virtualMachine === instance && vm.isGuestUp {
      vm.ipAddress = resolved[mac]
    }
  }

  public func waitUntilInactive() async {
    guard state.isActive else { return }
    let waiterID = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if !state.isActive || Task.isCancelled {
          continuation.resume()
        } else {
          inactiveWaiters[waiterID] = continuation
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        self?.resumeWaiter(id: waiterID)
      }
    }
  }

  public convenience init(config: VMConfig, store: VMStore) {
    self.init(config: config, store: store, microphoneAuthorizer: .live)
  }

  internal init(
    config: VMConfig,
    store: VMStore,
    microphoneAuthorizer: MicrophoneAuthorizer
  ) {
    self.id = config.id
    self.config = config
    self.store = store
    self.microphoneAuthorizer = microphoneAuthorizer
    super.init()
    if store.hasSavedState(id: id) { state = .saved }
  }

  public func makeInfo() -> VMInfo {
    VMInfo(
      config: config,
      state: state,
      ipAddress: ipAddress
    )
  }

  /// Boots the machine, or resumes it where it left off when it was saved.
  public func start(allowMicrophonePrompt: Bool = true) async throws {
    guard state == .stopped || state == .error || state == .saved else {
      throw VetroError.operation(
        "cannot start VM while in \(state.displayName) state"
      )
    }
    let acquired = try store.acquireLock(for: id, name: config.name)
    // Decided under the lock, so nothing can discard the file in between.
    let restoring = store.hasSavedState(id: id)
    unlink(store.savingStateURL(for: id).path)

    lastError = nil
    ipAddress = nil
    ipRefreshTask?.cancel()
    ipRefreshTask = nil
    clearShutdownRequested()
    canSaveState = false
    vmLock = acquired
    state = restoring ? .resuming : .starting

    var console: SerialConsole?
    do {
      if config.security.microphoneEnabled {
        try await microphoneAuthorizer.ensureAuthorized(
          vmName: config.name,
          restoring: restoring,
          allowPrompt: allowMicrophonePrompt
        )
        guard self.vmLock === acquired else {
          throw VetroError.operation(
            "\(config.name) was stopped before it finished starting"
          )
        }
      }
      let created = try SerialConsole()
      console = created
      let vzConfig = try VZConfigBuilder.build(
        for: config,
        store: store,
        serialConsole: created
      )
      canSaveState = (try? vzConfig.validateSaveRestoreSupport()) != nil
      let vm = VZVirtualMachine(configuration: vzConfig)
      vm.delegate = self
      serialConsole = created
      virtualMachine = vm
      if restoring {
        try await restoreSavedState(into: vm)
      } else {
        try await vm.start()
      }
      guard self.vmLock === acquired, self.virtualMachine === vm else {
        throw VetroError.operation(
          "\(config.name) was stopped before it finished starting"
        )
      }
      state = .running

      var updated = config
      updated.lastStartedAt = Date()
      config = updated
      if store.vmDirectoryExists(for: id) {
        try? store.save(updated)
      }
      scheduleIPRefresh()
    } catch {
      if self.vmLock === acquired {
        // Failing before the saved memory was used leaves it valid, so the
        // machine stays Paused and can be resumed (or force-stopped).
        let stillSaved = restoring && store.hasSavedState(id: id)
        console?.close()
        teardown(
          state: stillSaved ? .saved : .error,
          error: error.localizedDescription
        )
      } else {
        if serialConsole !== console { console?.close() }
        acquired.release()
      }
      throw error
    }
  }

  public func pause() async throws {
    try await transition(from: .running, through: .pausing, to: .paused) {
      try await $0.pause()
    }
  }

  public func resume(allowMicrophonePrompt: Bool = true) async throws {
    if state == .saved {
      return try await start(allowMicrophonePrompt: allowMicrophonePrompt)
    }
    try await transition(from: .paused, through: .resuming, to: .running) {
      try await $0.resume()
    }
    if state == .running {
      scheduleIPRefresh()
    }
  }

  /// Sends a graceful ACPI shutdown request without wedging `state`.
  public func requestStop() throws {
    guard let vm = virtualMachine, state == .running else {
      throw VetroError.operation("VM is not running")
    }
    do {
      try vm.requestStop()
      isShutdownRequested = true
      shutdownHintTask?.cancel()
      shutdownHintTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(10))
        guard let self, !Task.isCancelled, self.state == .running else {
          return
        }
        self.isShutdownRequested = false
      }
    } catch {
      clearShutdownRequested()
      state = mapVZState(vm.state)
      lastError = error.localizedDescription
      throw error
    }
  }

  /// Sends a graceful ACPI shutdown request, resuming first if paused.
  public func stopGracefully(allowMicrophonePrompt: Bool = true) async throws {
    if state.isPaused {
      try await resume(allowMicrophonePrompt: allowMicrophonePrompt)
    }
    try requestStop()
  }

  /// Immediately powers off the virtual machine.
  public func forceStop() async throws {
    clearShutdownRequested()
    if state == .saved {
      try store.discardSavedState(id: id, name: config.name)
      state = .stopped
      return
    }
    if isSaving {
      // `save()` still holds the lock and the VM; it stops it when done.
      saveCancelled = true
      await waitUntilInactive()
      return
    }
    if state == .stopping {
      await waitUntilInactive()
      return
    }
    guard let vm = virtualMachine else {
      if state == .resuming {
        store.removeSavedState(id: id)
      }
      teardown(state: .stopped, error: nil)
      return
    }
    state = .stopping
    do {
      try await vm.stop()
      if self.virtualMachine === vm {
        teardown(state: .stopped, error: nil)
      }
    } catch {
      if self.virtualMachine !== vm { return }
      if vm.state == .stopped {
        teardown(state: .stopped, error: nil)
        return
      }
      state = mapVZState(vm.state)
      lastError = error.localizedDescription
      throw error
    }
  }

  /// Restarts gracefully (ACPI + grace period), falling back to `forceStop()`.
  public func restart(gracePeriodSeconds: TimeInterval = 15.0) async throws {
    if state.isPaused { try? await resume() }
    if state == .running {
      try? requestStop()
      await Self.waitUntilInactive(
        [self], gracePeriodSeconds: gracePeriodSeconds)
    }
    if state.isActive { try await forceStop() }
    try await start()
  }

  /// Ejects the attached installer ISO (live via USB controller if running).
  public func ejectISO() async throws {
    // Restoring needs the exact devices it was saved with.
    guard state != .saved, !store.hasSavedState(id: id) else {
      throw mustShutDownError
    }
    if let vm = virtualMachine, isGuestUp {
      for controller in vm.usbControllers {
        for device in controller.usbDevices
        where device is VZUSBMassStorageDevice {
          try await controller.detach(device: device)
        }
      }
    }
    guard store.vmDirectoryExists(for: id) else {
      throw VetroError.operation("Virtual machine no longer exists")
    }
    var updated = config
    updated.isoPath = nil
    try store.save(updated)
    config = updated
  }

  /// Force stop is the way out for a paused machine that can't resume.
  private var mustShutDownError: VetroError {
    .operation("Shut down or force stop \(config.name) first")
  }

  /// Updates the VM configuration on disk. Hardware changes require stopped VM.
  public func updateConfig(_ updated: VMConfig) throws {
    guard updated.id == id else {
      throw VetroError.operation("cannot change VM identifier")
    }
    var normalized = updated
    normalized.name = try SecurityValidator.validateVMName(updated.name)
    try store.ensureUniqueName(normalized.name, excluding: id)
    normalized.emoji = try SecurityValidator.validateEmoji(updated.emoji)
    let isoChanged = normalized.isoPath != config.isoPath
    try SecurityValidator.validateConfig(
      normalized,
      validateISO: isoChanged,
      validateSharedFolders: false
    )
    let existingFolderPaths = Set(
      config.security.sharedFolders.map(\.hostPath)
    )
    for folder in normalized.security.sharedFolders
    where !existingFolderPaths.contains(folder.hostPath) {
      _ = try SecurityValidator.validateSharedFolderPath(folder.hostPath)
    }

    let hardwareChanged =
      normalized.cpuCount != config.cpuCount
      || normalized.memoryGiB != config.memoryGiB
      || normalized.diskSizeGiB != config.diskSizeGiB
      || normalized.displayWidth != config.displayWidth
      || normalized.displayHeight != config.displayHeight
      || normalized.security != config.security || isoChanged

    if hardwareChanged, state.isActive { throw mustShutDownError }
    // Held across the resize and save, so no other process starts it midway.
    let lock =
      hardwareChanged
      ? try store.acquireLock(for: id, name: config.name) : nil
    defer { lock?.release() }
    // Checked under the lock: a save may have finished just before it.
    if hardwareChanged, store.hasSavedState(id: id) { throw mustShutDownError }
    if normalized.diskSizeGiB != config.diskSizeGiB {
      try DiskImage.resize(
        at: store.diskURL(for: id),
        newSizeGiB: normalized.diskSizeGiB
      )
    }
    try store.save(normalized)
    config = normalized
  }

  public func reconfigureDisplay(width: Int, height: Int) {
    guard state == .running,
      let display = virtualMachine?.graphicsDevices.first?.displays.first
    else { return }
    let w = clampEven(
      width,
      SecurityValidator.minDisplayWidth,
      SecurityValidator.maxDisplayWidth
    )
    let h = clampEven(
      height,
      SecurityValidator.minDisplayHeight,
      SecurityValidator.maxDisplayHeight
    )
    if Int(display.sizeInPixels.width) == w
      && Int(display.sizeInPixels.height) == h
    {
      return
    }
    try? display.reconfigure(sizeInPixels: CGSize(width: w, height: h))
  }

  public func diskUsageBytes() -> (logical: Int64, allocated: Int64)? {
    DiskImage.usageBytes(at: store.diskURL(for: id))
  }

  internal func syncConfigFromDisk(_ updated: VMConfig) {
    if state.isActive {
      config.name = updated.name
      config.emoji = updated.emoji
    } else {
      config = updated
      if state != .error {
        state = store.hasSavedState(id: id) ? .saved : .stopped
      }
    }
  }

  /// Saves the guest's memory to disk and powers the instance off, so the
  /// next start resumes exactly where it left off.
  public func save() async throws {
    guard let vm = virtualMachine, state == .running || state == .paused
    else {
      throw VetroError.operation("VM is not running")
    }
    guard canSaveState else {
      throw VetroError.operation(
        "\(config.name) can't be saved with its current devices"
      )
    }
    if state == .running { try await pause() }
    guard self.virtualMachine === vm, state == .paused else {
      throw VetroError.operation("\(config.name) could not be paused")
    }

    state = .pausing
    isSaving = true
    saveCancelled = false
    defer { isSaving = false }
    let target = store.savedStateURL(for: id)
    let temp = store.savingStateURL(for: id)
    unlink(temp.path)
    var saveError: Error?
    do {
      try await vm.saveMachineStateTo(url: temp)
      if !saveCancelled {
        try POSIXIO.check(
          fchmodat(AT_FDCWD, temp.path, S_IRUSR | S_IWUSR, AT_SYMLINK_NOFOLLOW)
            == 0,
          "chmod saved state"
        )
        try POSIXIO.check(rename(temp.path, target.path) == 0, "rename")
      }
    } catch {
      saveError = error
    }
    unlink(temp.path)
    if let saveError, !saveCancelled {
      if self.virtualMachine === vm { state = mapVZState(vm.state) }
      throw saveError
    }

    // Stop quietly: this method tears down, so `guestDidStop` must not.
    vm.delegate = nil
    try? await vm.stop()
    guard self.virtualMachine === vm else { return }
    if saveCancelled {
      // Force Stop arrived mid-save: honor it and forget the memory, still
      // holding the lock.
      store.removeSavedState(id: id)
      teardown(state: .stopped, error: nil)
      throw VetroError.operation("\(config.name) was stopped while saving")
    }
    teardown(state: .saved, error: nil)
  }

  internal func setStateForTesting(_ newState: VMState) {
    state = newState
  }

  // MARK: - Private helpers

  internal static func waitUntilInactive(
    _ vms: [VMRuntime],
    gracePeriodSeconds: TimeInterval
  ) async {
    let active = vms.filter { $0.state.isActive }
    guard !active.isEmpty, gracePeriodSeconds > 0 else { return }
    let waitTask = Task { @MainActor in
      for vm in active where vm.state.isActive {
        await vm.waitUntilInactive()
      }
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: .seconds(gracePeriodSeconds))
      waitTask.cancel()
    }
    await waitTask.value
    timeoutTask.cancel()
  }

  private func transition(
    from expected: VMState,
    through mid: VMState,
    to target: VMState,
    operation: @MainActor (VZVirtualMachine) async throws -> Void
  ) async throws {
    guard state == expected, let vm = virtualMachine else {
      throw VetroError.operation("VM must be \(expected.rawValue)")
    }
    state = mid
    do {
      try await operation(vm)
      guard self.virtualMachine === vm else { return }
      state = target
    } catch {
      guard self.virtualMachine === vm else { throw error }
      state = mapVZState(vm.state)
      lastError = error.localizedDescription
      throw error
    }
  }

  /// Loads the saved memory into `vm` and resumes it. The saved file is
  /// removed before the guest runs again: its disk moves on from here, so
  /// that memory must never be restored a second time.
  private func restoreSavedState(into vm: VZVirtualMachine) async throws {
    do {
      try await vm.restoreMachineStateFrom(url: store.savedStateURL(for: id))
    } catch {
      store.removeSavedState(id: id)
      throw VetroError.operation(
        "\(config.name) couldn't continue where it left off, so it was "
          + "turned off. Start it again to boot from scratch. "
          + "(\(error.localizedDescription))"
      )
    }
    store.removeSavedState(id: id)
    try await vm.resume()
  }

  private func teardown(state newState: VMState, error: String?) {
    clearShutdownRequested()
    ipRefreshTask?.cancel()
    ipRefreshTask = nil
    ipAddress = nil
    serialConsole?.close()
    serialConsole = nil
    virtualMachine = nil
    vmLock?.release()
    vmLock = nil
    state = newState
    if let error { lastError = error }
    resumeAllWaiters()
  }

  private func scheduleIPRefresh() {
    ipRefreshTask?.cancel()
    guard config.security.networkMode == .nat, config.macAddress != nil else {
      ipRefreshTask = nil
      return
    }
    ipRefreshTask = Task { @MainActor [weak self] in
      let delays = [0, 2, 5, 10, 20, 35]
      for delay in delays {
        if delay > 0 {
          try? await Task.sleep(for: .seconds(delay))
        }
        guard let self, !Task.isCancelled, self.isGuestUp else { return }
        await self.refreshIPAddress()
        if self.ipAddress != nil { return }
      }
    }
  }

  private func resumeWaiter(id: UUID) {
    inactiveWaiters.removeValue(forKey: id)?.resume()
  }

  private func resumeAllWaiters() {
    let waiters = inactiveWaiters.values
    inactiveWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
  }

  private func clearShutdownRequested() {
    shutdownHintTask?.cancel()
    shutdownHintTask = nil
    isShutdownRequested = false
  }

  private func clampEven(_ value: Int, _ low: Int, _ high: Int) -> Int {
    min(max(value, low), high) & ~1
  }

  private func mapVZState(_ vzState: VZVirtualMachine.State) -> VMState {
    switch vzState {
    case .stopped: .stopped
    case .starting: .starting
    case .running: .running
    case .pausing, .saving: .pausing
    case .paused: .paused
    case .resuming, .restoring: .resuming
    case .stopping: .stopping
    case .error: .error
    @unknown default: .error
    }
  }

  private func handleDidStop(vmID: ObjectIdentifier, errorMessage: String?) {
    guard let current = virtualMachine, ObjectIdentifier(current) == vmID else {
      return
    }
    teardown(
      state: errorMessage == nil ? .stopped : .error,
      error: errorMessage
    )
  }
}

extension VMRuntime: VZVirtualMachineDelegate {
  nonisolated public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
    let vmID = ObjectIdentifier(virtualMachine)
    Task { @MainActor [weak self] in
      self?.handleDidStop(vmID: vmID, errorMessage: nil)
    }
  }

  nonisolated public func virtualMachine(
    _ virtualMachine: VZVirtualMachine,
    didStopWithError error: Error
  ) {
    let vmID = ObjectIdentifier(virtualMachine)
    let message = error.localizedDescription
    Task { @MainActor [weak self] in
      self?.handleDidStop(vmID: vmID, errorMessage: message)
    }
  }
}

// MARK: - VMManager

/// Top-level observable coordinator for all Vetro virtual machines.
@MainActor
@Observable
public final class VMManager {
  public let store: VMStore
  public private(set) var vms: [VMRuntime] = []
  public var lastError: String?

  @ObservationIgnored private var reportedReloadWarnings: Set<String> = []

  public let hostResources: HostResources = HostResources.current()

  public init(store: VMStore = VMStore()) {
    self.store = store
    reload()
  }

  public func reload() {
    do {
      let existing = Dictionary(uniqueKeysWithValues: vms.map { ($0.id, $0) })
      let (configs, warnings) = try store.loadAllWithDiagnostics()
      var loadedIDs: Set<UUID> = []
      var next: [VMRuntime] = configs.map { cfg in
        loadedIDs.insert(cfg.id)
        if let current = existing[cfg.id] {
          current.syncConfigFromDisk(cfg)
          return current
        }
        return VMRuntime(config: cfg, store: store)
      }
      for runtime in vms
      where runtime.state.isActive && !loadedIDs.contains(runtime.id) {
        next.append(runtime)
      }
      vms = next
      let currentWarnings = Set(warnings)
      reportedReloadWarnings.formIntersection(currentWarnings)
      let newWarnings = warnings.filter {
        reportedReloadWarnings.insert($0).inserted
      }
      if !newWarnings.isEmpty {
        lastError = newWarnings.joined(separator: "\n")
      }
    } catch {
      lastError = error.localizedDescription
    }
  }

  @discardableResult
  public func createVM(_ config: VMConfig) throws -> VMRuntime {
    let runtime = VMRuntime(config: try store.create(config), store: store)
    vms.append(runtime)
    return runtime
  }

  /// Instantly copies a stopped machine (see `VMStore.clone`).
  @discardableResult
  public func duplicateVM(id: UUID) throws -> VMRuntime {
    let runtime = VMRuntime(config: try store.clone(id: id), store: store)
    vms.append(runtime)
    return runtime
  }

  public func updateVM(_ config: VMConfig) throws {
    guard let runtime = vm(for: config.id) else {
      throw VetroError.operation("Virtual machine not found: \(config.id)")
    }
    try runtime.updateConfig(config)
  }

  public func deleteVM(id: UUID) async throws {
    if let runtime = vm(for: id), runtime.state.isActive {
      try await runtime.forceStop()
    }
    try store.delete(id: id)
    vms.removeAll { $0.id == id }
  }

  public func vm(for id: UUID) -> VMRuntime? {
    vms.first { $0.id == id }
  }

  /// Live machines that quitting cannot save (their devices don't allow it,
  /// or they are still starting).
  public var unsaveableVMs: [VMRuntime] {
    vms.filter { $0.state.isActive && !($0.isGuestUp && $0.canSaveState) }
  }

  /// Set while Vetro quits: the CLI can't start or change machines.
  public var isQuitting = false

  /// Waits, at most `timeout`, for machines to finish starting, pausing,
  /// resuming or stopping, so quitting sees settled states.
  public func settleTransitions(timeout: Duration = .seconds(15)) async {
    let deadline = ContinuousClock.now + timeout
    while vms.contains(where: { $0.state.isTransitioning }),
      ContinuousClock.now < deadline
    {
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  /// Saves every saveable live machine to disk, all at once, so they resume
  /// after Vetro reopens. Returns the machines that are still live.
  public func saveAllForQuit() async -> [VMRuntime] {
    // Each save awaits its own disk write, so they overlap on the main actor.
    // (A task group here trips the compiler's region isolation checker.)
    let saves = vms.filter { $0.isGuestUp && $0.canSaveState }.map { runtime in
      Task { try? await runtime.save() }
    }
    for save in saves { await save.value }
    return vms.filter { $0.state.isActive }
  }

  public func stopAllRunning(gracePeriodSeconds: TimeInterval = 15.0) async {
    for runtime in vms where runtime.state == .paused {
      try? await runtime.resume()
    }
    let running = vms.filter { $0.state == .running }
    for runtime in running { try? runtime.requestStop() }
    await VMRuntime.waitUntilInactive(
      running,
      gracePeriodSeconds: gracePeriodSeconds
    )
    for runtime in vms where runtime.state.isActive {
      try? await runtime.forceStop()
    }
  }
}

// MARK: - DHCPResolver

/// Minimal `/var/db/dhcpd_leases` parser for resolving a NAT VM's guest IP.
public enum DHCPResolver: Sendable {
  public static let defaultLeasesPath = "/var/db/dhcpd_leases"
  private static let maxLeasesBytes = 1_048_576

  /// Resolves several guests at once with a single leases read and at most
  /// one ARP table dump. Keys are the MAC strings as passed in.
  public static func ipAddresses(
    forMACs macAddresses: [String],
    leasesPath: String = defaultLeasesPath,
    now: Date = Date()
  ) -> [String: String] {
    let wanted = macAddresses.compactMap { mac in
      normalizeMAC(mac).map { (input: mac, key: $0) }
    }
    guard !wanted.isEmpty else { return [:] }

    var byMAC: [String: String] = [:]
    if let data = try? POSIXIO.readRegularFile(
      at: leasesPath,
      maxBytes: maxLeasesBytes,
      noFollow: false
    ),
      let contents = String(data: data, encoding: .utf8)
    {
      byMAC = parseLeases(contents, now: now)
    }
    // RFC 4361 DUID guests (e.g. Ubuntu Server `systemd-networkd`) lease
    // with `hw_address=ff,...`, so fall back to the kernel ARP table.
    if leasesPath == defaultLeasesPath,
      wanted.contains(where: { byMAC[$0.key] == nil }),
      let table = arpTableBuffer()
    {
      byMAC.merge(parseARPTable(table)) { lease, _ in lease }
    }

    var result: [String: String] = [:]
    for (input, key) in wanted {
      if let ip = byMAC[key] { result[input] = ip }
    }
    return result
  }

  /// Raw `sysctl(NET_RT_FLAGS, RTF_LLINFO)` dump of the kernel ARP table.
  private static func arpTableBuffer() -> Data? {
    var mib: [Int32] = [
      CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO,
    ]
    for _ in 0..<3 {
      var size = 0
      guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else {
        return nil
      }
      size = min(maxLeasesBytes, size + size / 8 + 256)
      var buf = [UInt8](repeating: 0, count: size)
      if sysctl(&mib, 6, &buf, &size, nil, 0) == 0 {
        return size > 0 ? Data(buf[0..<size]) : nil
      }
      if errno != ENOMEM { return nil }
    }
    return nil
  }

  /// Maps normalized MAC -> IPv4 for every link-layer entry in `buffer`,
  /// keeping the first entry seen for each MAC.
  internal static func parseARPTable(_ buffer: Data) -> [String: String] {
    let rtmSize = MemoryLayout<rt_msghdr>.size
    let sinSize = MemoryLayout<sockaddr_in>.size
    let sdlHeader = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8
    let requiredAddrs = RTA_DST | RTA_GATEWAY

    var table: [String: String] = [:]
    buffer.withUnsafeBytes { raw in
      var offset = 0
      while offset + rtmSize <= raw.count {
        let rtm = raw.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self)
        let msgLen = Int(rtm.rtm_msglen)
        guard msgLen >= rtmSize, offset + msgLen <= raw.count else { break }
        let msgEnd = offset + msgLen
        defer { offset = msgEnd }

        guard (rtm.rtm_addrs & requiredAddrs) == requiredAddrs else { continue }
        let saOffset = offset + rtmSize
        guard saOffset + sinSize <= msgEnd else { continue }
        let sin = raw.loadUnaligned(
          fromByteOffset: saOffset,
          as: sockaddr_in.self
        )
        guard sin.sin_family == sa_family_t(AF_INET) else { continue }

        let saLen = Int(sin.sin_len)
        let step = saLen > 0 ? ((saLen + 3) & ~3) : 4
        let sdlOffset = saOffset + step
        guard sdlOffset + sdlHeader <= msgEnd else { continue }

        let sdlLen = Int(raw[sdlOffset])
        let sdlFamily = raw[sdlOffset + 1]
        let sdlNLen = Int(raw[sdlOffset + 5])
        let sdlALen = Int(raw[sdlOffset + 6])
        let macOffset = sdlOffset + sdlHeader + sdlNLen
        guard sdlFamily == UInt8(AF_LINK),
          sdlALen == 6,
          sdlLen >= sdlHeader + sdlNLen + 6,
          macOffset + 6 <= min(msgEnd, sdlOffset + sdlLen)
        else { continue }
        let mac = (0..<6).map { String(format: "%02x", raw[macOffset + $0]) }
          .joined(separator: ":")
        guard table[mac] == nil else { continue }

        var addr = sin.sin_addr
        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &ipBuf, socklen_t(ipBuf.count)) != nil
        else { continue }
        table[mac] = ipBuf.withUnsafeBufferPointer {
          String(cString: $0.baseAddress!)
        }
      }
    }
    return table
  }

  /// Maps normalized MAC -> IPv4 of its latest unexpired lease.
  internal static func parseLeases(
    _ leasesText: String,
    now: Date = Date()
  ) -> [String: String] {
    let nowEpoch = UInt64(max(0, now.timeIntervalSince1970))
    var best: [String: (ip: String, expiry: UInt64)] = [:]

    // Every `{ ... }` block is a lease; the file starts with `{`, so the
    // first split element is already a lease (text without `}` is skipped).
    for rawBlock in leasesText.split(separator: "{") {
      guard let closeIdx = rawBlock.firstIndex(of: "}") else { continue }
      var fields: [String: String] = [:]
      for line in rawBlock[..<closeIdx].split(whereSeparator: \.isNewline) {
        guard let eq = line.firstIndex(of: "=") else { continue }
        let k = line[..<eq].trimmingCharacters(in: .whitespaces)
        let v = line[line.index(after: eq)...].trimmingCharacters(
          in: .whitespaces
        )
        fields[k] = v
      }
      guard let rawHW = fields["hw_address"],
        let ip = fields["ip_address"],
        isValidIPv4(ip)
      else { continue }
      let macStr = rawHW.hasPrefix("1,") ? String(rawHW.dropFirst(2)) : rawHW
      guard let mac = normalizeMAC(macStr) else { continue }
      let expiry = parseLeaseTimestamp(fields["lease"] ?? "")
      if expiry == 0 || expiry >= nowEpoch,
        expiry >= best[mac]?.expiry ?? 0
      {
        best[mac] = (ip, expiry)
      }
    }
    return best.mapValues(\.ip)
  }

  private static func isValidIPv4(_ address: String) -> Bool {
    var addr = in_addr()
    return address.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
  }

  private static func parseMACBytes(_ raw: String) -> [UInt8]? {
    let parts = raw.split { $0 == ":" || $0 == "," }
    guard parts.count == 6 else { return nil }
    let octets = parts.compactMap { UInt8($0, radix: 16) }
    return octets.count == 6 ? octets : nil
  }

  private static func normalizeMAC(_ raw: String) -> String? {
    parseMACBytes(raw)?.map { String(format: "%02x", $0) }.joined(
      separator: ":")
  }

  private static func parseLeaseTimestamp(_ raw: String) -> UInt64 {
    if raw.hasPrefix("0x") || raw.hasPrefix("0X") {
      return UInt64(raw.dropFirst(2), radix: 16) ?? 0
    }
    return UInt64(raw) ?? 0
  }
}
