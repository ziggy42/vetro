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
  }

  func revealMainWindow() {
    NSApplication.shared.activate(ignoringOtherApps: true)
    if let onRevealMainWindow {
      onRevealMainWindow()
    } else {
      _ = triggerShowMachinesMenuItem(in: NSApplication.shared.mainMenu)
    }
  }

  func openConsoleWindow(for vm: VMRuntime) {
    NSApplication.shared.activate(ignoringOtherApps: true)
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
      DispatchQueue.main.async { [weak self] in
        self?.apply(presentation)
      }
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
    DispatchQueue.main.async { [weak self] in
      self?.apply(presentation)
    }
  }

  private func apply(_ presentation: PendingManagerPresentation) {
    switch presentation {
    case .newMachine(let isoURL):
      newMachineRequest = NewMachineRequest(initialISOURL: isoURL)
    case .settings(let vm):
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
    NSApplication.shared.activate(ignoringOtherApps: true)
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
      // ConsoleWindowView's stoppedCanvasView surfaces vm.lastError inline.
      run(for: vm, when: [.stopped, .error], surfaceError: false) {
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
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip, forType: .string)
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
    if selectedVMID == targetID {
      selectedVMID = nil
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
    NSApplication.shared.setActivationPolicy(.regular)
    NSWindow.allowsAutomaticWindowTabbing = false
    if ipcServer == nil {
      let server = IPCServer(manager: manager)
      do {
        try server.start()
        ipcServer = server
      } catch {
        manager.lastError = error.localizedDescription
      }
    }
    registerSleepWakeObservers()
    NSApplication.shared.activate(ignoringOtherApps: true)
    ensureMainWindowPresentedOnLaunch()
  }

  private func ensureMainWindowPresentedOnLaunch() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
      guard let self else { return }
      let hasVisibleMain = NSApplication.shared.windows.contains {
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
    NSApplication.shared.activate(ignoringOtherApps: true)
    if !flag {
      coordinator.revealMainWindow()
    }
    return true
  }

  func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
    let menu = NSMenu()
    let activeVMs = manager.vms.filter { $0.state.isActive }
    let stoppedVMs = manager.vms.filter { !$0.state.isActive }

    for vm in activeVMs {
      let verb = vm.state == .paused ? "Resume" : "Open"
      let item = NSMenuItem(
        title: "\(verb) \(vm.config.emoji) \(vm.config.name)",
        action: #selector(openMachineFromDock(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = vm.id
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

    NSApplication.shared.activate(ignoringOtherApps: true)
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

    Task { @MainActor in
      await manager.stopAllRunning()
      self.ipcServer?.stop()
      self.ipcServer = nil
      NSApplication.shared.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}

/// Forwarding NSWindowDelegate that auto-hides the toolbar, menu bar, and Dock
/// in Full Screen while preserving SwiftUI's internal window delegate behavior.
private final class FullScreenToolbarDelegateProxy: NSObject, NSWindowDelegate {
  nonisolated(unsafe) weak var upstream: (any NSWindowDelegate)?

  init(upstream: (any NSWindowDelegate)?) {
    self.upstream = upstream
    super.init()
  }

  override func responds(to aSelector: Selector!) -> Bool {
    aSelector
      == #selector(
        NSWindowDelegate.window(_:willUseFullScreenPresentationOptions:)
      )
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
}

/// Configures window chrome (tabbing disallowed, canvas background, title
/// visibility lock, optional Full Screen proxy, and weak window capture).
private struct WindowChromeConfigurator: NSViewRepresentable {
  let titleVisibility: NSWindow.TitleVisibility
  let titlebarSeparatorStyle: NSTitlebarSeparatorStyle
  let enableFullScreenProxy: Bool
  var onWindowAttached: (@MainActor (NSWindow) -> Void)? = nil

  @MainActor
  final class Coordinator {
    var delegateProxy: FullScreenToolbarDelegateProxy?
    var desiredTitleVisibility: NSWindow.TitleVisibility = .hidden
    weak var observedWindow: NSWindow?
    var titleVisibilityObservation: NSKeyValueObservation?
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async {
      apply(to: view.window, coordinator: context.coordinator)
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    if let window = nsView.window {
      apply(to: window, coordinator: context.coordinator)
    } else {
      DispatchQueue.main.async {
        apply(to: nsView.window, coordinator: context.coordinator)
      }
    }
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.titleVisibilityObservation?.invalidate()
    coordinator.titleVisibilityObservation = nil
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
  private func apply(to window: NSWindow?, coordinator: Coordinator) {
    guard let window else { return }
    coordinator.desiredTitleVisibility = titleVisibility
    window.styleMask.insert(.resizable)
    window.tabbingMode = .disallowed
    window.isRestorable = false
    window.backgroundColor = VetroTheme.canvasNSColor
    if window.titleVisibility != titleVisibility {
      window.titleVisibility = titleVisibility
    }
    window.titlebarSeparatorStyle = titlebarSeparatorStyle
    onWindowAttached?(window)

    if coordinator.observedWindow !== window {
      coordinator.observedWindow = window
      coordinator.titleVisibilityObservation = window.observe(
        \.titleVisibility,
        options: [.new]
      ) { [weak coordinator] _, _ in
        let enforce = { @MainActor in
          guard let coordinator, let win = coordinator.observedWindow,
            win.titleVisibility != coordinator.desiredTitleVisibility
          else { return }
          win.titleVisibility = coordinator.desiredTitleVisibility
        }
        if Thread.isMainThread {
          MainActor.assumeIsolated(enforce)
        } else {
          Task { @MainActor in enforce() }
        }
      }
    }

    if enableFullScreenProxy {
      window.collectionBehavior.remove([.fullScreenNone, .fullScreenAuxiliary])
      window.collectionBehavior.insert(.fullScreenPrimary)
      if !(window.delegate is FullScreenToolbarDelegateProxy) {
        let proxy = FullScreenToolbarDelegateProxy(upstream: window.delegate)
        coordinator.delegateProxy = proxy
        window.delegate = proxy
      }
    }
  }
}

/// Focused scene actions exposed to standard macOS menu bar commands.
struct VetroActions {
  let newMachine: () -> Void
  let openSettings: () -> Void
  let showManager: () -> Void
  let deleteSelected: () -> Void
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
    .windowToolbarStyle(.unified)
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
    }
    .defaultSize(width: 1_120, height: 720)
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
        if let actions {
          actions.newMachine()
        } else {
          coordinator.requestManagerPresentation(.newMachine()) {
            revealManager()
          }
        }
      }
      .keyboardShortcut("n", modifiers: .command)
    }
    CommandGroup(replacing: .appSettings) {
      Button("Machine Settings…") {
        if let actions {
          actions.openSettings()
        } else if let vm = coordinator.selectedVM
          ?? coordinator.manager.vms
          .first
        {
          coordinator.requestManagerPresentation(.settings(vm)) {
            revealManager()
          }
        }
      }
      .keyboardShortcut(",", modifiers: .command)
      .disabled(
        !(actions?.canOpenSettings ?? !coordinator.manager.vms.isEmpty)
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
      Button("Show Machines") {
        if let actions {
          actions.showManager()
        } else {
          revealManager()
        }
      }
      .keyboardShortcut("0", modifiers: .command)
      Divider()
    }
  }

  @MainActor
  private func revealManager() {
    coordinator.onRevealMainWindow = { openWindow(id: "main") }
    coordinator.onOpenConsoleWindow = { openWindow(value: $0) }
    NSApplication.shared.activate(ignoringOtherApps: true)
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
    NSApplication.shared.orderFrontStandardAboutPanel(options: options)
  }

  private func aboutCredits() -> NSAttributedString {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let base: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 11.5),
      .foregroundColor: NSColor.secondaryLabelColor,
      .paragraphStyle: style,
    ]
    let credits = NSMutableAttributedString()
    let links = [
      ("GitHub", "https://github.com/ziggy42/vetro"),
      (
        "Apache 2.0 License",
        "https://github.com/ziggy42/vetro/blob/main/LICENSE"
      ),
    ]
    for (index, (title, url)) in links.enumerated() {
      if index > 0 {
        credits.append(NSAttributedString(string: "  ·  ", attributes: base))
      }
      var attrs = base
      attrs[.link] = URL(string: url)
      credits.append(NSAttributedString(string: title, attributes: attrs))
    }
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
        coordinator.newMachineRequest = NewMachineRequest(initialISOURL: nil)
      },
      onDropISO: { url in
        coordinator.newMachineRequest = NewMachineRequest(initialISOURL: url)
      }
    )
    .background(
      WindowChromeConfigurator(
        titleVisibility: .hidden,
        titlebarSeparatorStyle: .none,
        enableFullScreenProxy: false
      )
    )
    .onChange(of: manager.vms.map(\.id)) { _, ids in
      if let id = coordinator.selectedVMID, !ids.contains(id) {
        coordinator.selectedVMID = nil
      }
    }
    .onChange(of: manager.lastError) { _, error in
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
      if let error = manager.lastError {
        manager.lastError = nil
        coordinator.presentError(error)
      }
    }
    .onDisappear {
      coordinator.isManagerAttached = false
    }
    .focusedSceneValue(
      \.vetroActions,
      VetroActions(
        newMachine: {
          coordinator.newMachineRequest = NewMachineRequest(initialISOURL: nil)
        },
        openSettings: {
          if let vm = coordinator.selectedVM ?? manager.vms.first {
            coordinator.settingsVM = vm
          }
        },
        showManager: { openWindow(id: "main") },
        deleteSelected: {
          if let vm = coordinator.selectedVM {
            coordinator.pendingDeleteVM = vm
          }
        },
        canOpenSettings: !manager.vms.isEmpty,
        canDeleteSelected:
          coordinator.selectedVM != nil && !coordinator.hasOpenManagerModal
      )
    )
    .sheet(item: $coordinator.newMachineRequest) { request in
      NewVMSheet(manager: manager, initialISOPath: request.initialISOURL) {
        vm in
        coordinator.startOrResumeIfNeeded(vm)
        openWindow(value: vm.id)
      }
    }
    .sheet(item: $coordinator.settingsVM) { vm in
      VMSettingsSheet(vm: vm, manager: manager) { target in
        coordinator.requestManagerPresentation(.delete(target)) {}
      }
    }
    .confirmationDialog(
      coordinator.pendingDeleteVM.map { "Delete \"\($0.config.name)\"?" }
        ?? "Delete Machine?",
      isPresented: Binding.isPresent($coordinator.pendingDeleteVM),
      titleVisibility: .visible
    ) {
      Button("Delete Machine", role: .destructive) {
        if let vm = coordinator.pendingDeleteVM { coordinator.deleteVM(vm) }
      }
      Button("Cancel", role: .cancel) { coordinator.pendingDeleteVM = nil }
    } message: {
      Text(
        VetroTheme.deleteConfirmationMessage(for: coordinator.pendingDeleteVM))
    }
    .alert(
      "Operation Failed",
      isPresented: Binding.isPresent($coordinator.alertError)
    ) {
      Button("OK", role: .cancel) { coordinator.alertError = nil }
    } message: {
      Text(coordinator.alertError ?? "")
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
  @State private var displayController = VMDisplayController()
  @State private var showSettings = false
  @State private var pendingDeleteVM: VMRuntime?
  @State private var consoleError: String?

  private var vm: VMRuntime? {
    vmID.flatMap { manager.vm(for: $0) }
  }

  var body: some View {
    Group {
      if let vm {
        VMConsoleView(
          vm: vm,
          displayController: displayController,
          onCloseConsole: { dismiss() },
          onOpenSettings: { showSettings = true },
          onError: { consoleError = $0 }
        )
        .sheet(isPresented: $showSettings) {
          VMSettingsSheet(vm: vm, manager: manager) { target in
            DispatchQueue.main.async {
              pendingDeleteVM = target
            }
          }
        }
      } else {
        Color.black
      }
    }
    .background(
      WindowChromeConfigurator(
        titleVisibility: .visible,
        titlebarSeparatorStyle: .line,
        enableFullScreenProxy: true,
        onWindowAttached: { displayController.hostWindow = $0 }
      )
    )
    .onAppear {
      coordinator.onRevealMainWindow = { openWindow(id: "main") }
      coordinator.onOpenConsoleWindow = { openWindow(value: $0) }
      if vm == nil { dismiss() }
    }
    .onChange(of: vm == nil) { _, isMissing in
      if isMissing { dismiss() }
    }
    .focusedSceneValue(
      \.vetroActions,
      VetroActions(
        newMachine: {
          coordinator.requestManagerPresentation(.newMachine()) {
            openWindow(id: "main")
          }
        },
        openSettings: { showSettings = true },
        showManager: { openWindow(id: "main") },
        deleteSelected: {},
        canOpenSettings: vm != nil,
        canDeleteSelected: false
      )
    )
    .confirmationDialog(
      pendingDeleteVM.map { "Delete \"\($0.config.name)\"?" }
        ?? "Delete Machine?",
      isPresented: Binding.isPresent($pendingDeleteVM),
      titleVisibility: .visible
    ) {
      Button("Delete Machine", role: .destructive) {
        if let target = pendingDeleteVM {
          pendingDeleteVM = nil
          coordinator.deleteVM(target)
          dismiss()
        }
      }
      Button("Cancel", role: .cancel) { pendingDeleteVM = nil }
    } message: {
      Text(VetroTheme.deleteConfirmationMessage(for: pendingDeleteVM))
    }
    .alert("Operation Failed", isPresented: Binding.isPresent($consoleError)) {
      Button("OK", role: .cancel) { consoleError = nil }
    } message: {
      Text(consoleError ?? "")
    }
  }
}
