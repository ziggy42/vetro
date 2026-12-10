import AppKit
import SwiftUI
import VetroCore

/// Handles macOS desktop activation, IPC server lifecycle, sleep/wake, and quit.
@MainActor
final class VetroAppDelegate: NSObject, NSApplicationDelegate {
  let manager = VMManager()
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
  }

  func applicationShouldTerminateAfterLastWindowClosed(
    _ sender: NSApplication
  ) -> Bool { false }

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

/// Configures single-window Full Screen, auto-hiding toolbar, and canvas chrome.
private struct MainWindowConfigurator: NSViewRepresentable {
  let titleVisibility: NSWindow.TitleVisibility
  let titlebarSeparatorStyle: NSTitlebarSeparatorStyle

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
    window.collectionBehavior.remove([.fullScreenNone, .fullScreenAuxiliary])
    window.collectionBehavior.insert(.fullScreenPrimary)
    window.styleMask.insert(.resizable)
    window.tabbingMode = .disallowed
    window.backgroundColor = VetroTheme.canvasNSColor
    if window.titleVisibility != titleVisibility {
      window.titleVisibility = titleVisibility
    }
    window.titlebarSeparatorStyle = titlebarSeparatorStyle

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

    if !(window.delegate is FullScreenToolbarDelegateProxy) {
      let proxy = FullScreenToolbarDelegateProxy(upstream: window.delegate)
      coordinator.delegateProxy = proxy
      window.delegate = proxy
    }
  }
}

/// Focused scene actions exposed to standard macOS menu bar commands.
struct VetroActions {
  let newMachine: () -> Void
  let openSettings: () -> Void
  let showGallery: () -> Void
  let canOpenSettings: Bool
  let isInConsole: Bool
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

  var body: some Scene {
    Window("Vetro", id: "main") {
      WorkspaceWindowView(manager: appDelegate.manager)
        .frame(minWidth: 760, minHeight: 540)
    }
    .defaultSize(width: 1_080, height: 700)
    .windowToolbarStyle(.unified)
    .commands { VetroCommands() }
  }
}

/// Native macOS menu commands for Vetro.
struct VetroCommands: Commands {
  @FocusedValue(\.vetroActions) private var actions

  var body: some Commands {
    CommandGroup(replacing: .appInfo) {
      Button("About Vetro", action: showAboutPanel)
    }
    CommandGroup(replacing: .newItem) {
      Button("New Machine…") { actions?.newMachine() }
        .keyboardShortcut("n", modifiers: .command)
    }
    CommandGroup(replacing: .appSettings) {
      Button("Machine Settings…") { actions?.openSettings() }
        .keyboardShortcut(",", modifiers: .command)
        .disabled(!(actions?.canOpenSettings ?? false))
    }
    CommandMenu("Machine") {
      Button("Back to Gallery") { actions?.showGallery() }
        .keyboardShortcut("0", modifiers: .command)
        .disabled(!(actions?.isInConsole ?? false))
    }
  }

  @MainActor
  private func showAboutPanel() {
    NSApplication.shared.orderFrontStandardAboutPanel(
      options: [.credits: aboutCredits()]
    )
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

/// Single Vetro window transitioning in-place between Gallery and VM Console.
struct WorkspaceWindowView: View {
  let manager: VMManager

  @State private var activeVMID: UUID?
  @State private var showNewMachineSheet = false
  @State private var settingsVM: VMRuntime?
  @State private var pendingDeleteVM: VMRuntime?
  @State private var alertError: String?

  private var activeVM: VMRuntime? {
    activeVMID.flatMap { manager.vm(for: $0) }
  }

  var body: some View {
    Group {
      if let vm = activeVM {
        VMConsoleView(
          vm: vm,
          onBackToGallery: { activeVMID = nil },
          onOpenSettings: { settingsVM = vm },
          onError: { alertError = $0 }
        )
      } else {
        GalleryView(
          manager: manager,
          onCardAction: handleCardAction,
          onCreateNew: { showNewMachineSheet = true }
        )
      }
    }
    .background(
      MainWindowConfigurator(
        titleVisibility: activeVM == nil ? .hidden : .visible,
        titlebarSeparatorStyle: activeVM == nil ? .none : .line
      )
    )
    .onChange(of: activeVM == nil) { _, isMissing in
      if isMissing && activeVMID != nil { activeVMID = nil }
    }
    .focusedSceneValue(
      \.vetroActions,
      VetroActions(
        newMachine: { showNewMachineSheet = true },
        openSettings: {
          if let vm = activeVM ?? manager.vms.first { settingsVM = vm }
        },
        showGallery: { activeVMID = nil },
        canOpenSettings: activeVM != nil || !manager.vms.isEmpty,
        isInConsole: activeVM != nil
      )
    )
    .sheet(isPresented: $showNewMachineSheet) {
      NewVMSheet(manager: manager) { openVM($0) }
    }
    .sheet(item: $settingsVM) { vm in
      VMSettingsSheet(vm: vm, manager: manager) { pendingDeleteVM = $0 }
    }
    .confirmationDialog(
      pendingDeleteVM.map { "Delete \"\($0.config.name)\"?" }
        ?? "Delete Machine?",
      isPresented: isPresent($pendingDeleteVM),
      titleVisibility: .visible
    ) {
      Button("Delete Machine", role: .destructive) {
        if let vm = pendingDeleteVM { deleteVM(vm) }
      }
      Button("Cancel", role: .cancel) { pendingDeleteVM = nil }
    } message: {
      Text(deleteDialogMessage)
    }
    .alert("Operation Failed", isPresented: isPresent($alertError)) {
      Button("OK", role: .cancel) { alertError = nil }
    } message: {
      Text(alertError ?? "")
    }
  }

  // MARK: - Actions

  private func isPresent<T>(_ binding: Binding<T?>) -> Binding<Bool> {
    Binding(
      get: { binding.wrappedValue != nil },
      set: { if !$0 { binding.wrappedValue = nil } }
    )
  }

  private func run(
    for vm: VMRuntime? = nil,
    when allowedStates: Set<VMState>? = nil,
    _ operation: @escaping @MainActor () async throws -> Void
  ) {
    if let vm, let allowedStates, !allowedStates.contains(vm.state) { return }
    Task { @MainActor in
      if let vm, let allowedStates, !allowedStates.contains(vm.state) { return }
      do {
        try await operation()
      } catch {
        alertError = error.localizedDescription
      }
    }
  }

  private func handleCardAction(_ vm: VMRuntime, _ action: VMCardAction) {
    switch action {
    case .open:
      openVM(vm)
    case .pause:
      run(for: vm, when: [.running]) { try await vm.pause() }
    case .resume:
      activeVMID = vm.id
      run(for: vm, when: [.paused]) { try await vm.resume() }
    case .shutDown:
      do { try vm.requestStop() } catch {
        alertError = error.localizedDescription
      }
    case .forceStop:
      run { try await vm.forceStop() }
    case .settings:
      settingsVM = vm
    }
  }

  private func openVM(_ vm: VMRuntime) {
    activeVMID = vm.id
    switch vm.state {
    case .paused:
      run(for: vm, when: [.paused]) { try await vm.resume() }
    case .stopped, .error:
      run(for: vm, when: [.stopped, .error]) { try await vm.start() }
    default:
      break
    }
  }

  private func deleteVM(_ vm: VMRuntime) {
    let targetID = vm.id
    pendingDeleteVM = nil
    if activeVMID == targetID { activeVMID = nil }
    run { try await manager.deleteVM(id: targetID) }
  }

  private var deleteDialogMessage: String {
    guard let vm = pendingDeleteVM else { return "" }
    let detail =
      vm.diskUsageBytes().map {
        " (\(VetroTheme.formatBytes($0.allocated)) on disk)"
      } ?? ""
    return "This permanently deletes the machine configuration and disk"
      + "\(detail). This cannot be undone."
  }
}
