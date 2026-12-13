import AppKit
import Observation
import SwiftUI
import VetroCore

/// Identifies a New Machine sheet presentation, optionally pre-seeded with a
/// dropped installer image URL.
struct NewMachineRequest: Identifiable {
  let id = UUID()
  let initialISOURL: URL?
}

/// Deferred modal presentation queued until ManagerWindowView is attached.
enum PendingManagerPresentation {
  case newMachine(isoURL: URL? = nil)
  case settings(VMRuntime)
  case delete(VMRuntime)
}

/// Shared UI state and VM actions bridged across Manager, Consoles, and Dock.
@MainActor
@Observable
final class WorkspaceCoordinator {
  let manager: VMManager

  var newMachineRequest: NewMachineRequest?
  var selectedVMID: UUID?
  var settingsVM: VMRuntime?
  var pendingDeleteVM: VMRuntime?
  var queuedDeleteAfterSettings: VMRuntime?
  var alertError: String?
  var isManagerAttached = false
  var onRevealMainWindow: (() -> Void)?
  var onOpenConsoleWindow: ((UUID) -> Void)?
  var pendingConsoleVMID: UUID?

  private var pendingPresentation: PendingManagerPresentation?

  init(manager: VMManager) {
    self.manager = manager
  }

  var selectedVM: VMRuntime? {
    selectedVMID.flatMap { manager.vm(for: $0) }
  }

  var hasOpenManagerModal: Bool {
    newMachineRequest != nil || settingsVM != nil || pendingDeleteVM != nil
      || alertError != nil
  }

  func revealMainWindow() {
    NSApp.activate()
    if let onRevealMainWindow {
      onRevealMainWindow()
    } else {
      _ = triggerShowMachinesMenuItem(in: NSApp.mainMenu)
    }
  }

  func openConsoleWindow(for vm: VMRuntime) {
    vm.refreshExternalLockState()
    guard !vm.isLockedExternally else { return }
    NSApp.activate()
    startOrResumeIfNeeded(vm)
    if let onOpenConsoleWindow {
      onOpenConsoleWindow(vm.id)
    } else {
      pendingConsoleVMID = vm.id
      revealMainWindow()
    }
  }

  private func triggerShowMachinesMenuItem(in menu: NSMenu?) -> Bool {
    guard let menu else { return false }
    menu.delegate?.menuNeedsUpdate?(menu)
    menu.update()
    for (index, item) in menu.items.enumerated() {
      if item.title == "Show Machines" {
        menu.performActionForItem(at: index)
        return true
      }
      if triggerShowMachinesMenuItem(in: item.submenu) {
        return true
      }
    }
    return false
  }

  func requestManagerPresentation(
    _ presentation: PendingManagerPresentation,
    revealManager: () -> Void
  ) {
    if isManagerAttached {
      revealManager()
      apply(presentation)
    } else {
      pendingPresentation = presentation
      revealManager()
    }
  }

  func flushPendingPresentation() {
    guard isManagerAttached, let presentation = pendingPresentation else {
      return
    }
    pendingPresentation = nil
    apply(presentation)
  }

  private func apply(_ presentation: PendingManagerPresentation) {
    switch presentation {
    case .newMachine(let isoURL):
      guard !hasOpenManagerModal else { return }
      newMachineRequest = NewMachineRequest(initialISOURL: isoURL)
    case .settings(let vm):
      guard !hasOpenManagerModal else { return }
      settingsVM = vm
    case .delete(let vm):
      pendingDeleteVM = vm
    }
  }

  func presentError(_ message: String) {
    if isManagerAttached {
      alertError = message
      revealMainWindow()
      return
    }
    NSApp.activate()
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Operation Failed"
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    alert.runModal()
  }

  func run(
    for vm: VMRuntime? = nil,
    when allowedStates: Set<VMState>? = nil,
    surfaceError: Bool = true,
    _ operation: @escaping @MainActor () async throws -> Void
  ) {
    if let vm, let allowedStates, !allowedStates.contains(vm.state) { return }
    Task { @MainActor in
      if let vm, let allowedStates, !allowedStates.contains(vm.state) { return }
      do {
        try await operation()
      } catch {
        if surfaceError {
          presentError(error.localizedDescription)
        }
      }
    }
  }

  func startOrResumeIfNeeded(_ vm: VMRuntime) {
    switch vm.state {
    case .paused:
      run(for: vm, when: [.paused]) { try await vm.resume() }
    case .stopped, .error:
      run(for: vm, when: [.stopped, .error]) {
        try await vm.start()
      }
    default:
      break
    }
  }

  func handleAction(
    _ vm: VMRuntime,
    _ action: VMAction,
    openConsole: (UUID) -> Void,
    revealManager: () -> Void = {}
  ) {
    switch action {
    case .open:
      vm.refreshExternalLockState()
      guard !vm.isLockedExternally else { return }
      startOrResumeIfNeeded(vm)
      openConsole(vm.id)
    case .pause:
      run(for: vm, when: [.running]) { try await vm.pause() }
    case .resume:
      run(for: vm, when: [.paused]) { try await vm.resume() }
      openConsole(vm.id)
    case .shutDown:
      do { try vm.requestStop() } catch {
        presentError(error.localizedDescription)
      }
    case .forceStop:
      run { try await vm.forceStop() }
    case .copyIP:
      if let ip = vm.ipAddress, !ip.isEmpty {
        VetroTheme.copyToPasteboard(ip)
      }
    case .settings:
      requestManagerPresentation(.settings(vm), revealManager: revealManager)
    case .showInFinder:
      NSWorkspace.shared.activateFileViewerSelecting([
        manager.store.vmDirectory(for: vm.id)
      ])
    case .delete:
      requestManagerPresentation(.delete(vm), revealManager: revealManager)
    }
  }

  func deleteVM(_ vm: VMRuntime) {
    let targetID = vm.id
    if selectedVMID == targetID { selectedVMID = nil }
    if settingsVM?.id == targetID { settingsVM = nil }
    if queuedDeleteAfterSettings?.id == targetID {
      queuedDeleteAfterSettings = nil
    }
    pendingDeleteVM = nil
    run { try await self.manager.deleteVM(id: targetID) }
  }
}

/// Handles macOS desktop activation, IPC server lifecycle, sleep/wake, Dock
/// reopen & right-click menu, and graceful quit confirmation while keeping
/// running VMs alive when windows close.
@MainActor
final class VetroAppDelegate: NSObject, NSApplicationDelegate {
  let manager = VMManager()
  lazy var coordinator = WorkspaceCoordinator(manager: manager)
  private var ipcServer: IPCServer?
  private var workspaceObservers: [NSObjectProtocol] = []

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular)
    NSWindow.allowsAutomaticWindowTabbing = false
    if ipcServer == nil {
      let server = IPCServer(manager: manager)
      do {
        try server.start()
        ipcServer = server
      } catch VetroError.alreadyRunning {
        if handoffToExistingInstance() {
          return
        }
        manager.lastError =
          "Another Vetro instance is already running for this data directory."
      } catch {
        manager.lastError = error.localizedDescription
      }
    }
    registerSleepWakeObservers()
    NSApp.activate()
    ensureMainWindowPresentedOnLaunch()
  }

  private func handoffToExistingInstance() -> Bool {
    guard let bundleID = Bundle.main.bundleIdentifier else { return false }
    let currentPID = ProcessInfo.processInfo.processIdentifier
    let others = NSRunningApplication.runningApplications(
      withBundleIdentifier: bundleID
    ).filter { $0.processIdentifier != currentPID && !$0.isTerminated }
    guard let existing = others.first else { return false }
    existing.activate()
    NSApp.terminate(nil)
    return true
  }

  private func ensureMainWindowPresentedOnLaunch() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
      guard let self else { return }
      let hasVisibleMain = NSApp.windows.contains {
        $0.isVisible && $0.canBecomeMain
      }
      if !self.coordinator.isManagerAttached && !hasVisibleMain {
        self.coordinator.revealMainWindow()
      }
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(
    _ sender: NSApplication
  ) -> Bool { false }

  func applicationShouldHandleReopen(
    _ sender: NSApplication,
    hasVisibleWindows flag: Bool
  ) -> Bool {
    NSApp.activate()
    if !flag {
      coordinator.revealMainWindow()
    }
    return true
  }

  func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
    manager.refreshExternalStates()
    let menu = NSMenu()
    let activeVMs = manager.vms.filter { $0.isBusy }
    let stoppedVMs = manager.vms.filter { !$0.isBusy }

    for vm in activeVMs {
      let isExternal = vm.isLockedExternally && !vm.state.isActive
      let title =
        isExternal
        ? "In CLI: \(vm.config.emoji) \(vm.config.name)"
        : "\(vm.state == .paused ? "Resume" : "Open") "
          + "\(vm.config.emoji) \(vm.config.name)"
      let item = NSMenuItem(
        title: title,
        action: isExternal ? nil : #selector(openMachineFromDock(_:)),
        keyEquivalent: ""
      )
      item.target = isExternal ? nil : self
      item.representedObject = vm.id
      item.isEnabled = !isExternal
      menu.addItem(item)
    }

    if !activeVMs.isEmpty && !stoppedVMs.isEmpty {
      menu.addItem(.separator())
    }

    for vm in stoppedVMs {
      let item = NSMenuItem(
        title: "Start \(vm.config.emoji) \(vm.config.name)",
        action: #selector(openMachineFromDock(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = vm.id
      menu.addItem(item)
    }

    if !manager.vms.isEmpty {
      menu.addItem(.separator())
    }

    if !coordinator.isManagerAttached {
      let showItem = NSMenuItem(
        title: "Show Machines",
        action: #selector(showMachinesFromDock(_:)),
        keyEquivalent: ""
      )
      showItem.target = self
      menu.addItem(showItem)
    }

    let newItem = NSMenuItem(
      title: "New Machine…",
      action: #selector(newMachineFromDock(_:)),
      keyEquivalent: ""
    )
    newItem.target = self
    menu.addItem(newItem)

    return menu
  }

  @objc private func openMachineFromDock(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? UUID,
      let vm = manager.vm(for: id)
    else { return }
    coordinator.openConsoleWindow(for: vm)
  }

  @objc private func showMachinesFromDock(_ sender: NSMenuItem) {
    coordinator.revealMainWindow()
  }

  @objc private func newMachineFromDock(_ sender: NSMenuItem) {
    coordinator.requestManagerPresentation(.newMachine()) {
      coordinator.revealMainWindow()
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    let center = NSWorkspace.shared.notificationCenter
    for observer in workspaceObservers {
      center.removeObserver(observer)
    }
    workspaceObservers.removeAll()
    ipcServer?.stop()
    ipcServer = nil
  }

  private func registerSleepWakeObservers() {
    guard workspaceObservers.isEmpty else { return }
    let center = NSWorkspace.shared.notificationCenter
    let pairs: [(Notification.Name, @MainActor (VMManager) -> Void)] = [
      (NSWorkspace.willSleepNotification, { $0.handleHostWillSleep() }),
      (NSWorkspace.didWakeNotification, { $0.handleHostDidWake() }),
    ]
    workspaceObservers = pairs.map { name, handler in
      center.addObserver(forName: name, object: nil, queue: .main) {
        [weak self] _ in
        Task { @MainActor in
          if let manager = self?.manager { handler(manager) }
        }
      }
    }
  }

  func applicationShouldTerminate(
    _ sender: NSApplication
  ) -> NSApplication.TerminateReply {
    let activeCount = manager.vms.filter { $0.state.isActive }.count
    guard activeCount > 0 else {
      ipcServer?.stop()
      ipcServer = nil
      return .terminateNow
    }

    NSApp.activate()
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText =
      activeCount == 1
      ? "1 Virtual Machine Is Still Active"
      : "\(activeCount) Virtual Machines Are Still Active"
    alert.informativeText =
      "Quitting Vetro will stop active virtual machines. Save your work "
      + "inside the machine before quitting."
    alert.addButton(withTitle: "Stop All & Quit")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else {
      return .terminateCancel
    }

    ipcServer?.stop()
    ipcServer = nil
    Task { @MainActor in
      await manager.stopAllRunning()
      NSApp.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}

/// Forwarding NSWindowDelegate for Console windows that auto-hides the toolbar,
/// menu bar, and Dock in Full Screen and reports Full Screen state & animation
/// transitions directly.
private final class FullScreenToolbarDelegateProxy: NSObject, NSWindowDelegate {
  nonisolated(unsafe) weak var upstream: (any NSWindowDelegate)?
  let onFullScreenChanged: @MainActor (Bool) -> Void
  let onTransitionChanged: @MainActor (Bool) -> Void

  init(
    upstream: (any NSWindowDelegate)?,
    onFullScreenChanged: @escaping @MainActor (Bool) -> Void,
    onTransitionChanged: @escaping @MainActor (Bool) -> Void
  ) {
    self.upstream = upstream
    self.onFullScreenChanged = onFullScreenChanged
    self.onTransitionChanged = onTransitionChanged
    super.init()
  }

  override func responds(to aSelector: Selector!) -> Bool {
    aSelector
      == #selector(
        NSWindowDelegate.window(_:willUseFullScreenPresentationOptions:)
      )
      || aSelector == #selector(NSWindowDelegate.windowWillEnterFullScreen(_:))
      || aSelector == #selector(NSWindowDelegate.windowDidEnterFullScreen(_:))
      || aSelector
        == #selector(NSWindowDelegate.windowDidFailToEnterFullScreen(_:))
      || aSelector == #selector(NSWindowDelegate.windowWillExitFullScreen(_:))
      || aSelector == #selector(NSWindowDelegate.windowDidExitFullScreen(_:))
      || aSelector
        == #selector(NSWindowDelegate.windowDidFailToExitFullScreen(_:))
      || super.responds(to: aSelector)
      || (upstream?.responds(to: aSelector) ?? false)
  }

  override func forwardingTarget(for aSelector: Selector!) -> Any? {
    if let upstream, upstream.responds(to: aSelector) { return upstream }
    return super.forwardingTarget(for: aSelector)
  }

  func window(
    _ window: NSWindow,
    willUseFullScreenPresentationOptions proposedOptions:
      NSApplication.PresentationOptions
  ) -> NSApplication.PresentationOptions {
    var options =
      upstream?.window?(
        window,
        willUseFullScreenPresentationOptions: proposedOptions
      ) ?? proposedOptions
    options.formUnion([
      .fullScreen, .autoHideMenuBar, .autoHideDock, .autoHideToolbar,
    ])
    return options
  }

  func windowWillEnterFullScreen(_ notification: Notification) {
    upstream?.windowWillEnterFullScreen?(notification)
    let notifyFullScreen = onFullScreenChanged
    let notifyTransition = onTransitionChanged
    MainActor.assumeIsolated {
      notifyTransition(true)
      notifyFullScreen(true)
    }
  }

  func windowDidEnterFullScreen(_ notification: Notification) {
    upstream?.windowDidEnterFullScreen?(notification)
    let notifyFullScreen = onFullScreenChanged
    let notifyTransition = onTransitionChanged
    MainActor.assumeIsolated {
      notifyFullScreen(true)
      notifyTransition(false)
    }
  }

  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    upstream?.windowDidFailToEnterFullScreen?(window)
    let notifyFullScreen = onFullScreenChanged
    let notifyTransition = onTransitionChanged
    MainActor.assumeIsolated {
      notifyFullScreen(false)
      notifyTransition(false)
    }
  }

  func windowWillExitFullScreen(_ notification: Notification) {
    upstream?.windowWillExitFullScreen?(notification)
    let notifyTransition = onTransitionChanged
    MainActor.assumeIsolated { notifyTransition(true) }
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    upstream?.windowDidExitFullScreen?(notification)
    let notifyFullScreen = onFullScreenChanged
    let notifyTransition = onTransitionChanged
    MainActor.assumeIsolated {
      notifyFullScreen(false)
      notifyTransition(false)
    }
  }

  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    upstream?.windowDidFailToExitFullScreen?(window)
    let notifyTransition = onTransitionChanged
    MainActor.assumeIsolated { notifyTransition(false) }
  }
}

/// Lightweight KVO-free accessor for the Manager window ensuring seamless
/// canvas background, zero titlebar separator, background-area dragging, and
/// passive mouse-down clearing of any active keyboard focus ring.
private struct ManagerWindowAccessor: NSViewRepresentable {
  let onMouseDown: @MainActor () -> Void

  @MainActor
  final class Coordinator {
    weak var observedWindow: NSWindow?
    var mouseMonitor: Any?
    var isDismantled = false
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async {
      configure(window: view.window, coordinator: context.coordinator)
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    configure(window: nsView.window, coordinator: context.coordinator)
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.isDismantled = true
    if let monitor = coordinator.mouseMonitor {
      NSEvent.removeMonitor(monitor)
      coordinator.mouseMonitor = nil
    }
    coordinator.observedWindow = nil
  }

  @MainActor
  private func configure(window: NSWindow?, coordinator: Coordinator) {
    guard !coordinator.isDismantled, let window else { return }
    if coordinator.observedWindow !== window {
      coordinator.observedWindow = window
      window.isRestorable = false
      window.backgroundColor = VetroTheme.canvasNSColor
      window.titlebarSeparatorStyle = .none
      window.isMovableByWindowBackground = true
    }

    if coordinator.mouseMonitor == nil {
      let notify = onMouseDown
      coordinator.mouseMonitor = NSEvent.addLocalMonitorForEvents(
        matching: .leftMouseDown
      ) { [weak coordinator] event in
        if let win = coordinator?.observedWindow, event.window === win {
          notify()
        }
        return event
      }
    }
  }
}

/// Minimal Console-only NSViewRepresentable installing Full Screen toolbar
/// auto-hide behavior and clean teardown guarding against late attachment.
private struct ConsoleWindowAccessor: NSViewRepresentable {
  let onFullScreenChanged: @MainActor (Bool) -> Void
  let onTransitionChanged: @MainActor (Bool) -> Void

  @MainActor
  final class Coordinator {
    var delegateProxy: FullScreenToolbarDelegateProxy?
    weak var observedWindow: NSWindow?
    var isDismantled = false
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async {
      attach(to: view.window, coordinator: context.coordinator)
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    attach(to: nsView.window, coordinator: context.coordinator)
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.isDismantled = true
    let window = nsView.window ?? coordinator.observedWindow
    if let window, let proxy = coordinator.delegateProxy,
      window.delegate === proxy
    {
      window.delegate = proxy.upstream
    }
    coordinator.delegateProxy = nil
    coordinator.observedWindow = nil
  }

  @MainActor
  private func attach(to window: NSWindow?, coordinator: Coordinator) {
    guard !coordinator.isDismantled, let window else { return }
    window.isRestorable = false
    window.titlebarSeparatorStyle = .line
    if coordinator.observedWindow !== window {
      coordinator.observedWindow = window
      onFullScreenChanged(window.styleMask.contains(.fullScreen))
    }
    if !(window.delegate is FullScreenToolbarDelegateProxy) {
      let proxy = FullScreenToolbarDelegateProxy(
        upstream: window.delegate,
        onFullScreenChanged: onFullScreenChanged,
        onTransitionChanged: onTransitionChanged
      )
      coordinator.delegateProxy = proxy
      window.delegate = proxy
    }
  }
}

/// Focused scene hooks exposed to standard macOS menu bar commands.
struct VetroActions {
  let openSettings: () -> Void
  let deleteSelected: () -> Void
  let canCreateMachine: Bool
  let canOpenSettings: Bool
  let canDeleteSelected: Bool
}

private struct VetroActionsKey: FocusedValueKey {
  typealias Value = VetroActions
}

extension FocusedValues {
  var vetroActions: VetroActions? {
    get { self[VetroActionsKey.self] }
    set { self[VetroActionsKey.self] = newValue }
  }
}

/// Shared delete confirmation dialog and error alert modifier for Vetro windows.
private struct VMWindowAlertsModifier: ViewModifier {
  @Binding var pendingDeleteVM: VMRuntime?
  @Binding var errorMessage: String?
  let onConfirmDelete: (VMRuntime) -> Void

  func body(content: Content) -> some View {
    content
      .confirmationDialog(
        pendingDeleteVM.map { "Delete \"\($0.config.name)\"?" }
          ?? "Delete Machine?",
        isPresented: Binding.isPresent($pendingDeleteVM),
        titleVisibility: .visible
      ) {
        Button("Delete Machine", role: .destructive) {
          if let vm = pendingDeleteVM {
            onConfirmDelete(vm)
          }
        }
        Button("Cancel", role: .cancel) { pendingDeleteVM = nil }
      } message: {
        Text(VetroTheme.deleteConfirmationMessage(for: pendingDeleteVM))
      }
      .alert(
        "Operation Failed",
        isPresented: Binding.isPresent($errorMessage)
      ) {
        Button("OK", role: .cancel) { errorMessage = nil }
      } message: {
        Text(errorMessage ?? "")
      }
  }
}

extension View {
  fileprivate func vmAlerts(
    pendingDelete: Binding<VMRuntime?>,
    error: Binding<String?>,
    onConfirmDelete: @escaping (VMRuntime) -> Void
  ) -> some View {
    modifier(
      VMWindowAlertsModifier(
        pendingDeleteVM: pendingDelete,
        errorMessage: error,
        onConfirmDelete: onConfirmDelete
      )
    )
  }
}

@main
struct VetroApp: App {
  @NSApplicationDelegateAdaptor(VetroAppDelegate.self) private var appDelegate

  init() {
    UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
  }

  var body: some Scene {
    Window("Vetro", id: "main") {
      ManagerWindowView(
        manager: appDelegate.manager,
        coordinator: appDelegate.coordinator
      )
      .frame(minWidth: 400, minHeight: 280)
    }
    .defaultSize(width: 480, height: 380)
    .windowToolbarStyle(.unified(showsTitle: false))
    .defaultLaunchBehavior(.presented)
    .restorationBehavior(.disabled)
    .commands { VetroCommands(coordinator: appDelegate.coordinator) }

    WindowGroup(for: UUID.self) { $vmID in
      ConsoleWindowView(
        vmID: vmID,
        manager: appDelegate.manager,
        coordinator: appDelegate.coordinator
      )
      .frame(minWidth: 760, minHeight: 540)
      .windowFullScreenBehavior(.enabled)
    }
    .defaultSize(width: 1_120, height: 752)
    .windowToolbarStyle(.unified)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
  }
}

/// Native macOS menu commands for Vetro (with zero-window coordinator fallback).
struct VetroCommands: Commands {
  let coordinator: WorkspaceCoordinator
  @FocusedValue(\.vetroActions) private var actions
  @Environment(\.openWindow) private var openWindow

  var body: some Commands {
    CommandGroup(replacing: .appInfo) {
      Button("About Vetro", action: showAboutPanel)
    }
    CommandGroup(replacing: .newItem) {
      Button("New Machine…") {
        coordinator.requestManagerPresentation(.newMachine()) {
          revealManager()
        }
      }
      .keyboardShortcut("n", modifiers: .command)
      .disabled(
        !(actions?.canCreateMachine ?? !coordinator.hasOpenManagerModal)
      )
    }
    CommandGroup(replacing: .appSettings) {
      Button("Machine Settings…") {
        if let actions {
          actions.openSettings()
        } else if let vm = coordinator.selectedVM
          ?? coordinator.manager.vms.first
        {
          coordinator.requestManagerPresentation(.settings(vm)) {
            revealManager()
          }
        }
      }
      .keyboardShortcut(",", modifiers: .command)
      .disabled(
        !(actions?.canOpenSettings
          ?? (!coordinator.manager.vms.isEmpty
            && !coordinator.hasOpenManagerModal))
      )
    }
    CommandGroup(after: .pasteboard) {
      Divider()
      Button("Delete Machine…", role: .destructive) {
        actions?.deleteSelected()
      }
      .keyboardShortcut(.delete, modifiers: .command)
      .disabled(!(actions?.canDeleteSelected ?? false))
    }
    CommandGroup(before: .windowList) {
      Button("Show Machines", action: revealManager)
        .keyboardShortcut("0", modifiers: .command)
      Divider()
    }
  }

  @MainActor
  private func revealManager() {
    coordinator.onRevealMainWindow = { openWindow(id: "main") }
    coordinator.onOpenConsoleWindow = { openWindow(value: $0) }
    NSApp.activate()
    openWindow(id: "main")
  }

  @MainActor
  private func showAboutPanel() {
    var options: [NSApplication.AboutPanelOptionKey: Any] = [
      .credits: aboutCredits()
    ]
    if Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
      == nil
    {
      options[.applicationVersion] = VetroVersion.current
    }
    NSApp.orderFrontStandardAboutPanel(options: options)
  }

  private func aboutCredits() -> NSAttributedString {
    let markdown =
      "[GitHub](https://github.com/ziggy42/vetro)  ·  "
      + "[Apache 2.0 License](https://github.com/ziggy42/vetro/blob/main/LICENSE)"
    let parsed = (try? AttributedString(markdown: markdown)) ?? ""
    let credits = NSMutableAttributedString(parsed)
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    credits.addAttributes(
      [
        .font: NSFont.systemFont(ofSize: 11.5),
        .foregroundColor: NSColor.secondaryLabelColor,
        .paragraphStyle: style,
      ],
      range: NSRange(location: 0, length: credits.length)
    )
    return credits
  }
}

/// Main Optical Glass VM Manager window hosting ManagerView, sheets, and
/// destructive delete / error dialogs.
struct ManagerWindowView: View {
  let manager: VMManager
  @Bindable var coordinator: WorkspaceCoordinator

  @Environment(\.openWindow) private var openWindow

  var body: some View {
    ManagerView(
      manager: manager,
      selectedVMID: $coordinator.selectedVMID,
      isModalPresented: coordinator.hasOpenManagerModal,
      onAction: { vm, action in
        coordinator.handleAction(
          vm,
          action,
          openConsole: { openWindow(value: $0) }
        )
      },
      onCreateNew: {
        guard !coordinator.hasOpenManagerModal else { return }
        coordinator.newMachineRequest = NewMachineRequest(initialISOURL: nil)
      },
      onDropISO: { url in
        guard !coordinator.hasOpenManagerModal else { return }
        coordinator.newMachineRequest = NewMachineRequest(initialISOURL: url)
      }
    )
    .background(
      ManagerWindowAccessor {
        if coordinator.selectedVMID != nil {
          coordinator.selectedVMID = nil
        }
      }
    )
    .onChange(of: manager.vms.map(\.id)) { _, ids in
      if let id = coordinator.selectedVMID, !ids.contains(id) {
        coordinator.selectedVMID = nil
      }
      if let vm = coordinator.settingsVM, !ids.contains(vm.id) {
        coordinator.settingsVM = nil
      }
      if let vm = coordinator.pendingDeleteVM, !ids.contains(vm.id) {
        coordinator.pendingDeleteVM = nil
      }
      if let vm = coordinator.queuedDeleteAfterSettings, !ids.contains(vm.id) {
        coordinator.queuedDeleteAfterSettings = nil
      }
    }
    .onChange(of: manager.lastError, initial: true) { _, error in
      if let error {
        manager.lastError = nil
        coordinator.presentError(error)
      }
    }
    .onAppear {
      coordinator.onRevealMainWindow = { openWindow(id: "main") }
      coordinator.onOpenConsoleWindow = { openWindow(value: $0) }
      coordinator.isManagerAttached = true
      coordinator.flushPendingPresentation()
      if let id = coordinator.pendingConsoleVMID {
        coordinator.pendingConsoleVMID = nil
        openWindow(value: id)
      }
    }
    .onDisappear {
      coordinator.isManagerAttached = false
    }
    .focusedSceneValue(
      \.vetroActions,
      VetroActions(
        openSettings: {
          guard !coordinator.hasOpenManagerModal,
            let vm = coordinator.selectedVM ?? manager.vms.first
          else { return }
          coordinator.settingsVM = vm
        },
        deleteSelected: {
          guard !coordinator.hasOpenManagerModal,
            let vm = coordinator.selectedVM,
            !vm.isLockedExternally
          else { return }
          coordinator.pendingDeleteVM = vm
        },
        canCreateMachine: !coordinator.hasOpenManagerModal,
        canOpenSettings:
          !manager.vms.isEmpty && !coordinator.hasOpenManagerModal,
        canDeleteSelected:
          coordinator.selectedVM != nil
          && !(coordinator.selectedVM?.isLockedExternally ?? false)
          && !coordinator.hasOpenManagerModal
      )
    )
    .sheet(item: $coordinator.newMachineRequest) { request in
      NewVMSheet(manager: manager, initialISOPath: request.initialISOURL) {
        vm in
        coordinator.startOrResumeIfNeeded(vm)
        openWindow(value: vm.id)
      }
    }
    .sheet(
      item: $coordinator.settingsVM,
      onDismiss: {
        if let target = coordinator.queuedDeleteAfterSettings {
          coordinator.queuedDeleteAfterSettings = nil
          if manager.vm(for: target.id) != nil {
            coordinator.pendingDeleteVM = target
          }
        }
      }
    ) { vm in
      VMSettingsSheet(vm: vm, manager: manager) { target in
        coordinator.queuedDeleteAfterSettings = target
      }
    }
    .vmAlerts(
      pendingDelete: $coordinator.pendingDeleteVM,
      error: $coordinator.alertError
    ) { vm in
      coordinator.deleteVM(vm)
    }
  }
}

/// Dedicated per-VM Console window (`WindowGroup(for: UUID.self)`).
struct ConsoleWindowView: View {
  let vmID: UUID?
  let manager: VMManager
  let coordinator: WorkspaceCoordinator

  @Environment(\.dismiss) private var dismiss
  @Environment(\.openWindow) private var openWindow
  @State private var isFullScreen = false
  @State private var isTransitioningFullScreen = false
  @State private var showSettings = false
  @State private var queuedDeleteVM: VMRuntime?
  @State private var pendingDeleteVM: VMRuntime?
  @State private var consoleError: String?

  private var vm: VMRuntime? {
    vmID.flatMap { manager.vm(for: $0) }
  }

  private var hasModal: Bool {
    showSettings || pendingDeleteVM != nil || consoleError != nil
  }

  var body: some View {
    Group {
      if let vm {
        VMConsoleView(
          vm: vm,
          isFullScreen: isFullScreen,
          isTransitioningFullScreen: isTransitioningFullScreen,
          onCloseConsole: { dismiss() },
          onOpenSettings: {
            if !hasModal { showSettings = true }
          },
          onError: { consoleError = $0 }
        )
        .sheet(
          isPresented: $showSettings,
          onDismiss: {
            if let target = queuedDeleteVM {
              queuedDeleteVM = nil
              if manager.vm(for: target.id) != nil {
                pendingDeleteVM = target
              }
            }
          }
        ) {
          VMSettingsSheet(vm: vm, manager: manager) { target in
            queuedDeleteVM = target
          }
        }
      } else {
        Color.black
      }
    }
    .containerBackground(VetroTheme.consoleBackdrop, for: .window)
    .background(
      ConsoleWindowAccessor(
        onFullScreenChanged: { isFullScreen = $0 },
        onTransitionChanged: { isTransitioningFullScreen = $0 }
      )
    )
    .onAppear {
      coordinator.onRevealMainWindow = { openWindow(id: "main") }
      coordinator.onOpenConsoleWindow = { openWindow(value: $0) }
    }
    .onChange(of: vm == nil, initial: true) { _, isMissing in
      if isMissing { dismiss() }
    }
    .focusedSceneValue(
      \.vetroActions,
      VetroActions(
        openSettings: {
          if vm != nil && !hasModal { showSettings = true }
        },
        deleteSelected: {},
        canCreateMachine: !hasModal && !coordinator.hasOpenManagerModal,
        canOpenSettings: vm != nil && !hasModal,
        canDeleteSelected: false
      )
    )
    .vmAlerts(
      pendingDelete: $pendingDeleteVM,
      error: $consoleError
    ) { target in
      pendingDeleteVM = nil
      coordinator.deleteVM(target)
      dismiss()
    }
  }
}
