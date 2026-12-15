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
    case .paused, .saved:
      run(for: vm, when: [.paused, .saved]) { try await vm.resume() }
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
      startOrResumeIfNeeded(vm)
      openConsole(vm.id)
    case .pause:
      run(for: vm, when: [.running]) { try await vm.pause() }
    case .resume:
      run(for: vm, when: [.paused, .saved]) { try await vm.resume() }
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
    case .duplicate:
      duplicateVM(vm)
    case .delete:
      requestManagerPresentation(.delete(vm), revealManager: revealManager)
    }
  }

  /// Like Finder's Duplicate, selects the copy so ⌘, renames it and
  /// Return starts it.
  func duplicateVM(_ vm: VMRuntime) {
    guard vm.canDuplicate else { return }
    do {
      selectedVMID = try manager.duplicateVM(id: vm.id).id
    } catch {
      presentError(error.localizedDescription)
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

/// Handles macOS desktop activation, IPC server lifecycle, Dock reopen &
/// right-click menu, and graceful quit confirmation while keeping running VMs
/// alive when windows close.
@MainActor
final class VetroAppDelegate: NSObject, NSApplicationDelegate {
  let manager = VMManager()
  lazy var coordinator = WorkspaceCoordinator(manager: manager)
  private var ipcServer: IPCServer?
  /// Set while a quit is in progress, so a second ⌘Q is ignored.
  private var isTerminating = false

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
    let menu = NSMenu()
    let activeVMs = manager.vms.filter { $0.isBusy }
    let stoppedVMs = manager.vms.filter { !$0.isBusy }

    for vm in activeVMs {
      let item = NSMenuItem(
        title: "\(vm.state.isPaused ? "Resume" : "Open") "
          + "\(vm.config.emoji) \(vm.config.name)",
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

  @objc private func newMachineFromDock(_ sender: NSMenuItem) {
    coordinator.requestManagerPresentation(.newMachine()) {
      coordinator.revealMainWindow()
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    ipcServer?.stop()
    ipcServer = nil
  }

  /// Quitting saves running and paused machines to disk, so they show as
  /// Paused and resume where they left off next time. Only machines that
  /// cannot be saved need a decision, asked before anything is touched so
  /// Cancel changes nothing.
  func applicationShouldTerminate(
    _ sender: NSApplication
  ) -> NSApplication.TerminateReply {
    guard !isTerminating else { return .terminateLater }
    guard manager.vms.contains(where: { $0.state.isActive }) else {
      ipcServer?.stop()
      ipcServer = nil
      return .terminateNow
    }
    isTerminating = true
    // The CLI can't start or change machines while they are put away.
    manager.isQuitting = true
    Task { @MainActor in
      await manager.settleTransitions()
      let unsaveable = manager.unsaveableVMs
      guard unsaveable.isEmpty || confirmShutDown(unsaveable) else {
        return cancelTermination()
      }
      // A save can still fail (a full disk, say): ask before shutting
      // those down too.
      let failed = await manager.saveAllForQuit().filter { vm in
        !unsaveable.contains { $0 === vm }
      }
      guard failed.isEmpty || confirmShutDown(failed) else {
        return cancelTermination()
      }
      await manager.stopAllRunning()
      ipcServer?.stop()
      ipcServer = nil
      NSApp.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  private func cancelTermination() {
    isTerminating = false
    manager.isQuitting = false
    NSApp.reply(toApplicationShouldTerminate: false)
  }

  private func confirmShutDown(_ vms: [VMRuntime]) -> Bool {
    NSApp.activate()
    let alert = NSAlert()
    alert.alertStyle = .warning
    if vms.count == 1 {
      alert.messageText = "\(vms[0].config.name) Can’t Be Paused"
      alert.informativeText =
        "Quitting Vetro will shut it down. Save your work inside the "
        + "machine before quitting."
    } else {
      alert.messageText = "\(vms.count) Machines Can’t Be Paused"
      alert.informativeText =
        "Quitting Vetro will shut them down. Save your work inside the "
        + "machines before quitting."
    }
    alert.addButton(withTitle: "Shut Down & Quit")
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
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

/// Console window hook reporting Full Screen state and transitions from
/// `NSWindow` notifications. AppKit only reports a failed transition to the
/// window delegate (which SwiftUI owns), so a watchdog resyncs from the
/// window's real style mask if a transition never completes.
private struct ConsoleWindowAccessor: NSViewRepresentable {
  let onFullScreenChanged: @MainActor (Bool) -> Void
  let onTransitionChanged: @MainActor (Bool) -> Void

  @MainActor
  final class Coordinator {
    weak var window: NSWindow?
    var observers: [any NSObjectProtocol] = []
    var watchdog: Task<Void, Never>?

    func detach() {
      observers.forEach(NotificationCenter.default.removeObserver)
      observers = []
      watchdog?.cancel()
      watchdog = nil
      window = nil
    }
  }

  /// Plain view reporting the window it is attached to.
  final class AttachView: NSView {
    var onWindow: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let window { onWindow?(window) }
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> AttachView {
    let view = AttachView()
    let coordinator = context.coordinator
    view.onWindow = { attach(to: $0, coordinator: coordinator) }
    return view
  }

  func updateNSView(_ nsView: AttachView, context: Context) {}

  static func dismantleNSView(_ nsView: AttachView, coordinator: Coordinator) {
    nsView.onWindow = nil
    coordinator.detach()
  }

  private func attach(to window: NSWindow, coordinator: Coordinator) {
    guard coordinator.window !== window else { return }
    coordinator.detach()
    coordinator.window = window
    window.isRestorable = false
    window.titlebarSeparatorStyle = .line

    let fullScreen = onFullScreenChanged
    let transition = onTransitionChanged
    let settle: @MainActor () -> Void = { [weak window, weak coordinator] in
      coordinator?.watchdog?.cancel()
      coordinator?.watchdog = nil
      fullScreen(window?.styleMask.contains(.fullScreen) ?? false)
      transition(false)
    }
    let begin: @MainActor (Bool) -> Void = { [weak coordinator] entering in
      guard let coordinator else { return }
      transition(true)
      if entering { fullScreen(true) }
      coordinator.watchdog?.cancel()
      coordinator.watchdog = Task { @MainActor in
        try? await Task.sleep(for: .seconds(3))
        if !Task.isCancelled { settle() }
      }
    }
    let handlers: [(Notification.Name, @MainActor () -> Void)] = [
      (NSWindow.willEnterFullScreenNotification, { begin(true) }),
      (NSWindow.willExitFullScreenNotification, { begin(false) }),
      (NSWindow.didEnterFullScreenNotification, settle),
      (NSWindow.didExitFullScreenNotification, settle),
    ]
    coordinator.observers = handlers.map { name, handler in
      NotificationCenter.default.addObserver(
        forName: name,
        object: window,
        queue: .main
      ) { _ in MainActor.assumeIsolated(handler) }
    }
    // Report the initial state after this attachment pass: mutating SwiftUI
    // state from inside `viewDidMoveToWindow` warns about modifying state
    // during a view update.
    DispatchQueue.main.async { [weak window] in
      fullScreen(window?.styleMask.contains(.fullScreen) ?? false)
    }
  }
}

/// Focused scene hooks exposed to standard macOS menu bar commands.
struct VetroActions {
  let openSettings: () -> Void
  let deleteSelected: () -> Void
  let duplicateSelected: () -> Void
  let canCreateMachine: Bool
  let canOpenSettings: Bool
  let canDeleteSelected: Bool
  let canDuplicateSelected: Bool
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
      Button("Duplicate Machine") { actions?.duplicateSelected() }
        .keyboardShortcut("d", modifiers: .command)
        .disabled(!(actions?.canDuplicateSelected ?? false))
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
    CommandGroup(replacing: .help) {
      Button("Vetro Documentation", action: openDocumentation)
    }
  }

  @MainActor
  private func openDocumentation() {
    if let url = URL(string: VetroVersion.docsURL) {
      NSWorkspace.shared.open(url)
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
      "[Documentation](\(VetroVersion.docsURL))  ·  "
      + "[GitHub](https://github.com/ziggy42/vetro)  ·  "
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

/// Main VM Manager window hosting ManagerView, sheets, and confirmation/error
/// dialogs.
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
            let vm = coordinator.selectedVM
          else { return }
          coordinator.pendingDeleteVM = vm
        },
        duplicateSelected: {
          guard !coordinator.hasOpenManagerModal,
            let vm = coordinator.selectedVM
          else { return }
          coordinator.duplicateVM(vm)
        },
        canCreateMachine: !coordinator.hasOpenManagerModal,
        canOpenSettings:
          !manager.vms.isEmpty && !coordinator.hasOpenManagerModal,
        canDeleteSelected:
          coordinator.selectedVM != nil && !coordinator.hasOpenManagerModal,
        canDuplicateSelected: (coordinator.selectedVM?.canDuplicate ?? false)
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
    .windowToolbarFullScreenVisibility(.onHover)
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
        duplicateSelected: {},
        canCreateMachine: !hasModal && !coordinator.hasOpenManagerModal,
        canOpenSettings: vm != nil && !hasModal,
        canDeleteSelected: false,
        canDuplicateSelected: false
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
