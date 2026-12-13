import Darwin
import Foundation

/// Wire limits and defaults for local Vetro Unix-socket IPC.
public enum IPCConstants: Sendable {
  public static let maxPayloadBytes = 64 * 1_024
  public static let ioTimeoutSeconds = 5
  public static let maxConcurrentClients = 32
}

/// Wire and JSON representation of a virtual machine.
public struct VMInfo: Codable, Sendable, Equatable {
  public let id: UUID
  public let name: String
  public let emoji: String
  public let state: String
  public let cpuCount: Int
  public let memoryGiB: Int
  public let diskSizeGiB: Int
  public let isoPath: String?
  public let ipAddress: String?
  public let networkMode: NetworkMode
  public let clipboardSharing: Bool
  public let microphoneEnabled: Bool
  public let audioOutputEnabled: Bool
  public let sharedFolderCount: Int
  public let createdAt: Date
  public let lastStartedAt: Date?

  public init(config: VMConfig, state: VMState, ipAddress: String? = nil) {
    self.id = config.id
    self.name = config.name
    self.emoji = config.emoji
    self.state = state.rawValue
    self.cpuCount = config.cpuCount
    self.memoryGiB = config.memoryGiB
    self.diskSizeGiB = config.diskSizeGiB
    self.isoPath = config.isoPath
    self.ipAddress = ipAddress
    self.networkMode = config.security.networkMode
    self.clipboardSharing = config.security.clipboardSharing
    self.microphoneEnabled = config.security.microphoneEnabled
    self.audioOutputEnabled = config.security.audioOutputEnabled
    self.sharedFolderCount = config.security.sharedFolders.count
    self.createdAt = config.createdAt
    self.lastStartedAt = config.lastStartedAt
  }
}

/// Parameters for creating a VM over IPC or the CLI.
public struct CreateVMParams: Codable, Sendable, Equatable {
  public let name: String
  public let emoji: String?
  public var isoPath: String
  public let cpuCount: Int?
  public let memoryGiB: Int?
  public let diskSizeGiB: Int?
  public let clipboardSharing: Bool?
  public let networkMode: NetworkMode?

  public init(
    name: String,
    emoji: String? = nil,
    isoPath: String,
    cpuCount: Int? = nil,
    memoryGiB: Int? = nil,
    diskSizeGiB: Int? = nil,
    clipboardSharing: Bool? = nil,
    networkMode: NetworkMode? = nil
  ) {
    self.name = name
    self.emoji = emoji
    self.isoPath = isoPath
    self.cpuCount = cpuCount
    self.memoryGiB = memoryGiB
    self.diskSizeGiB = diskSizeGiB
    self.clipboardSharing = clipboardSharing
    self.networkMode = networkMode
  }

  public func makeConfig() throws -> VMConfig {
    let iso = try SecurityValidator.validateISOPath(isoPath)
    var cfg = VMConfig.makeDefault(
      name: name,
      emoji: emoji ?? "🐧",
      isoPath: iso.path
    )
    if let cpuCount { cfg.cpuCount = cpuCount }
    if let memoryGiB { cfg.memoryGiB = memoryGiB }
    if let diskSizeGiB { cfg.diskSizeGiB = diskSizeGiB }
    if let clipboardSharing { cfg.security.clipboardSharing = clipboardSharing }
    if let networkMode { cfg.security.networkMode = networkMode }
    try SecurityValidator.validateConfig(cfg)
    return cfg
  }
}

/// Supported IPC commands between `vetro` CLI and `Vetro.app`.
public enum IPCCommand: String, Codable, Sendable {
  case list, info, create, start, pause, resume, stop, forceStop, delete
  case attachConsole
}

/// Newline-delimited JSON request envelope.
public struct IPCRequest: Codable, Sendable, Equatable {
  public let command: IPCCommand
  public let identifier: String?
  public let create: CreateVMParams?

  public init(
    command: IPCCommand,
    identifier: String? = nil,
    create: CreateVMParams? = nil
  ) {
    self.command = command
    self.identifier = identifier
    self.create = create
  }
}

/// Newline-delimited JSON response envelope.
public struct IPCResponse: Codable, Sendable, Equatable {
  public let ok: Bool
  public let message: String?
  public let error: String?
  public let vm: VMInfo?
  public let vms: [VMInfo]?

  public init(
    ok: Bool,
    message: String? = nil,
    error: String? = nil,
    vm: VMInfo? = nil,
    vms: [VMInfo]? = nil
  ) {
    self.ok = ok
    self.message = message
    self.error = error
    self.vm = vm
    self.vms = vms
  }

  public static func failure(_ message: String) -> IPCResponse {
    IPCResponse(ok: false, error: message)
  }
}

// MARK: - Same-User Unix Domain Socket Client

public struct IPCClient: Sendable {
  public let socketURL: URL
  public let maxPayloadBytes: Int
  public let ioTimeoutSeconds: Int

  public init(
    socketURL: URL = VMStore().socketURL,
    maxPayloadBytes: Int = IPCConstants.maxPayloadBytes,
    ioTimeoutSeconds: Int = IPCConstants.ioTimeoutSeconds
  ) {
    self.socketURL = socketURL
    self.maxPayloadBytes = maxPayloadBytes
    self.ioTimeoutSeconds = ioTimeoutSeconds
  }

  public func isServerRunning() -> Bool {
    IPCSocketIO.isListening(socketPath: socketURL.path)
  }

  public func send(_ request: IPCRequest) throws -> IPCResponse {
    let fd = try IPCSocketIO.connect(
      path: socketURL.path,
      timeoutSeconds: ioTimeoutSeconds
    )
    defer { close(fd) }
    return try exchange(request, fd: fd).response
  }

  public func openConsole(
    identifier: String
  ) throws -> (fd: Int32, vm: VMInfo, initialOutput: Data) {
    let fd = try IPCSocketIO.connect(
      path: socketURL.path,
      timeoutSeconds: ioTimeoutSeconds
    )
    do {
      let (resp, rem) = try exchange(
        IPCRequest(command: .attachConsole, identifier: identifier),
        fd: fd
      )
      guard resp.ok, let vm = resp.vm else {
        throw VetroError.operation(resp.error ?? "failed to attach to console")
      }
      IPCSocketIO.setTimeouts(fd: fd, seconds: 0)
      return (fd, vm, rem)
    } catch {
      close(fd)
      throw error
    }
  }

  private func exchange(
    _ request: IPCRequest,
    fd: Int32
  ) throws -> (response: IPCResponse, remainder: Data) {
    try IPCSocketIO.writeLine(
      fd: fd,
      data: VMStore.makeEncoder().encode(request)
    )
    let (line, rem) = try IPCSocketIO.readLineWithRemainder(
      fd: fd,
      maxBytes: maxPayloadBytes,
      timeoutSeconds: ioTimeoutSeconds
    )
    guard !line.isEmpty else {
      throw VetroError.ipcError("server closed connection without response")
    }
    return (
      try VMStore.makeDecoder().decode(IPCResponse.self, from: line), rem
    )
  }
}

// MARK: - Same-User Unix Domain Socket Server

/// Same-user Unix domain socket server hosted by `Vetro.app`.
public final class IPCServer: @unchecked Sendable {
  public let socketURL: URL

  private let manager: VMManager
  private let maxPayloadBytes: Int
  private let ioTimeoutSeconds: Int
  private let maxConcurrentClients: Int
  private let peerValidator: @Sendable (Int32) -> Bool

  private let stateLock = NSLock()
  private var listenFD: Int32 = -1
  private var isRunning = false
  private var activeClients = 0
  private let acceptQueue = DispatchQueue(
    label: "com.vetro.ipc.accept",
    qos: .utility
  )
  private let clientQueue = DispatchQueue(
    label: "com.vetro.ipc.client",
    qos: .userInitiated,
    attributes: .concurrent
  )

  public convenience init(
    manager: VMManager,
    socketURL: URL? = nil,
    maxPayloadBytes: Int = IPCConstants.maxPayloadBytes,
    ioTimeoutSeconds: Int = IPCConstants.ioTimeoutSeconds,
    maxConcurrentClients: Int = IPCConstants.maxConcurrentClients
  ) {
    self.init(
      manager: manager,
      socketURL: socketURL ?? manager.store.socketURL,
      maxPayloadBytes: maxPayloadBytes,
      ioTimeoutSeconds: ioTimeoutSeconds,
      maxConcurrentClients: maxConcurrentClients,
      peerValidator: { IPCSocketIO.verifySameUserPeer(fd: $0) }
    )
  }

  init(
    manager: VMManager,
    socketURL: URL,
    maxPayloadBytes: Int = IPCConstants.maxPayloadBytes,
    ioTimeoutSeconds: Int = IPCConstants.ioTimeoutSeconds,
    maxConcurrentClients: Int = IPCConstants.maxConcurrentClients,
    peerValidator: @escaping @Sendable (Int32) -> Bool
  ) {
    self.manager = manager
    self.socketURL = socketURL
    self.maxPayloadBytes = maxPayloadBytes
    self.ioTimeoutSeconds = ioTimeoutSeconds
    self.maxConcurrentClients = max(1, maxConcurrentClients)
    self.peerValidator = peerValidator
  }

  deinit { stop() }

  public func start() throws {
    if stateLock.withLock({ isRunning }) { return }
    try manager.store.ensureDirectories()
    let path = socketURL.path
    try verifyParentDirectory(socketURL.deletingLastPathComponent().path)

    var existing = stat()
    if lstat(path, &existing) == 0 {
      guard (existing.st_mode & S_IFMT) == S_IFSOCK else {
        throw VetroError.ipcError("refusing to replace non-socket at \(path)")
      }
      if IPCSocketIO.isListening(socketPath: path) {
        throw VetroError.ipcError(
          "another Vetro instance is listening at \(path)")
      }
      unlinkSocketIfSocket(path)
    }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    try IPCSocketIO.check(fd >= 0, "create socket")
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

    var didBind = false
    var started = false
    defer {
      if !started {
        close(fd)
        if didBind { unlinkSocketIfSocket(path) }
      }
    }

    let bound = try IPCSocketIO.withSockAddr(path: path) { bind(fd, $0, $1) }
    try IPCSocketIO.check(bound == 0, "bind socket at \(path)")
    didBind = true

    var boundStat = stat()
    try IPCSocketIO.check(
      lstat(path, &boundStat) == 0
        && (boundStat.st_mode & S_IFMT) == S_IFSOCK
        && chmod(path, S_IRUSR | S_IWUSR) == 0,
      "secure socket permissions"
    )
    try IPCSocketIO.check(listen(fd, 16) == 0, "listen on socket")

    started = true
    stateLock.withLock {
      listenFD = fd
      isRunning = true
    }
    acceptQueue.async { [weak self] in self?.acceptLoop(serverFD: fd) }
  }

  public func stop() {
    let (fd, wasRunning): (Int32, Bool) = stateLock.withLock {
      let state = (listenFD, isRunning)
      listenFD = -1
      isRunning = false
      return state
    }
    if fd >= 0 {
      shutdown(fd, SHUT_RDWR)
      close(fd)
    }
    if wasRunning { unlinkSocketIfSocket(socketURL.path) }
  }

  private func verifyParentDirectory(_ dirPath: String) throws {
    var info = stat()
    guard lstat(dirPath, &info) == 0,
      (info.st_mode & S_IFMT) == S_IFDIR,
      info.st_uid == geteuid(),
      (info.st_mode & 0o077) == 0
    else {
      throw VetroError.ipcError("unsafe socket parent directory: \(dirPath)")
    }
  }

  private func unlinkSocketIfSocket(_ path: String) {
    var info = stat()
    if lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK {
      unlink(path)
    }
  }

  private func acceptLoop(serverFD: Int32) {
    while stateLock.withLock({ isRunning && listenFD == serverFD }) {
      let clientFD = accept(serverFD, nil, nil)
      if clientFD < 0 {
        if errno == EINTR { continue }
        break
      }
      _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)

      let admitted = stateLock.withLock { () -> Bool in
        guard activeClients < maxConcurrentClients else { return false }
        activeClients += 1
        return true
      }
      guard admitted else {
        close(clientFD)
        continue
      }

      clientQueue.async { [weak self] in
        guard let self else {
          close(clientFD)
          return
        }
        defer { self.stateLock.withLock { self.activeClients -= 1 } }
        self.serveClient(fd: clientFD)
      }
    }
  }

  private func serveClient(fd: Int32) {
    defer { close(fd) }
    IPCSocketIO.configureSocket(fd: fd, timeoutSeconds: ioTimeoutSeconds)
    guard peerValidator(fd) else {
      sendResponse(.failure("unauthorized peer UID"), to: fd)
      return
    }

    let request: IPCRequest
    do {
      let rawLine = try IPCSocketIO.readLineWithRemainder(
        fd: fd,
        maxBytes: maxPayloadBytes,
        timeoutSeconds: ioTimeoutSeconds
      ).line
      guard !rawLine.isEmpty else { return }
      request = try VMStore.makeDecoder().decode(IPCRequest.self, from: rawLine)
    } catch {
      sendResponse(.failure(error.localizedDescription), to: fd)
      return
    }

    if request.command == .attachConsole {
      serveConsoleAttachment(identifier: request.identifier, fd: fd)
      return
    }
    sendResponse(syncOnMainActor { await self.handle(request) }, to: fd)
  }

  @discardableResult
  private func sendResponse(_ response: IPCResponse, to fd: Int32) -> Bool {
    guard let encoded = try? VMStore.makeEncoder().encode(response) else {
      return false
    }
    return (try? IPCSocketIO.writeLine(fd: fd, data: encoded)) != nil
  }

  private final class Box<T>: @unchecked Sendable { var value: T? }

  private func syncOnMainActor<T: Sendable>(
    _ work: @MainActor @Sendable @escaping () async -> T
  ) -> T {
    let sem = DispatchSemaphore(value: 0)
    let box = Box<T>()
    Task { @MainActor in
      box.value = await work()
      sem.signal()
    }
    sem.wait()
    return box.value!
  }

  private func serveConsoleAttachment(identifier: String?, fd: Int32) {
    let (response, console): (IPCResponse, SerialConsole?) = syncOnMainActor {
      do {
        let rt = try self.resolve(identifier)
        guard rt.state == .running, let console = rt.serialConsole else {
          throw VetroError.operation("'\(rt.config.name)' is not running")
        }
        try console.reserveClient()
        return (
          self.okVM("Connected to \(rt.config.emoji) \(rt.config.name)", rt),
          console
        )
      } catch {
        return (.failure(error.localizedDescription), nil)
      }
    }

    let sent = sendResponse(response, to: fd)
    guard response.ok, let console else { return }
    guard sent else {
      console.releaseReservation()
      return
    }
    IPCSocketIO.setTimeouts(fd: fd, seconds: 0)
    console.bridgeReservedClient(fd: fd)
  }

  @MainActor
  private func handle(_ request: IPCRequest) async -> IPCResponse {
    do {
      switch request.command {
      case .list:
        return IPCResponse(ok: true, vms: manager.vms.map { $0.makeInfo() })
      case .info:
        return IPCResponse(
          ok: true, vm: try resolve(request.identifier).makeInfo())
      case .create:
        guard let params = request.create else {
          return .failure("missing create parameters")
        }
        let rt = try manager.createVM(try params.makeConfig())
        return okVM("Created \(rt.config.name)", rt)
      case .start, .pause, .resume, .stop, .forceStop:
        let rt = try resolve(request.identifier)
        let prefix: String
        switch request.command {
        case .start:
          try await rt.start()
          prefix = "Started"
        case .pause:
          try await rt.pause()
          prefix = "Paused"
        case .resume:
          try await rt.resume()
          prefix = "Resumed"
        case .stop:
          try rt.requestStop()
          prefix = "Sent shutdown signal to"
        default:
          try await rt.forceStop()
          prefix = "Stopped"
        }
        return okVM("\(prefix) \(rt.config.name)", rt)
      case .delete:
        let rt = try resolve(request.identifier)
        let info = VMInfo(config: rt.config, state: .stopped)
        try await manager.deleteVM(id: rt.id)
        return IPCResponse(ok: true, message: "Deleted \(info.name)", vm: info)
      case .attachConsole:
        return .failure("attachConsole requires a streaming connection")
      }
    } catch {
      return .failure(error.localizedDescription)
    }
  }

  @MainActor
  private func okVM(_ message: String, _ rt: VMRuntime) -> IPCResponse {
    IPCResponse(ok: true, message: message, vm: rt.makeInfo())
  }

  @MainActor
  private func resolve(_ identifier: String?) throws -> VMRuntime {
    guard let identifier, !identifier.isEmpty else {
      throw VetroError.ipcError("missing machine name or UUID")
    }
    return try VMStore.resolveVM(identifier: identifier, in: manager.vms)
  }
}

// MARK: - POSIX Unix Socket Helpers

enum IPCSocketIO {
  static func makeEncoder() -> JSONEncoder { VMStore.makeEncoder() }
  static func makeDecoder() -> JSONDecoder { VMStore.makeDecoder() }

  static func check(_ ok: Bool, _ label: String, code: Int32 = errno) throws {
    guard ok else {
      throw VetroError.ipcError("\(label): \(POSIXIO.errorString(code))")
    }
  }

  static func makeUnixAddress(path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    addr.sun_family = sa_family_t(AF_UNIX)
    let utf8 = Array(path.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    guard !utf8.isEmpty, !utf8.contains(0), utf8.count <= maxLen else {
      throw VetroError.ipcError("invalid socket path")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      raw.initializeMemory(as: UInt8.self, repeating: 0)
      for (i, byte) in utf8.enumerated() { raw[i] = byte }
    }
    return addr
  }

  static func withSockAddr<R>(
    path: String,
    _ body: (UnsafePointer<sockaddr>, socklen_t) -> R
  ) throws -> R {
    var addr = try makeUnixAddress(path: path)
    return withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
  }

  static func configureSocket(fd: Int32, timeoutSeconds: Int) {
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var one: Int32 = 1
    _ = setsockopt(
      fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    setTimeouts(fd: fd, seconds: timeoutSeconds)
  }

  static func setTimeouts(fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    let size = socklen_t(MemoryLayout<timeval>.size)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size)
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, size)
  }

  static func verifySameUserPeer(fd: Int32) -> Bool {
    var euid: uid_t = 0
    var egid: gid_t = 0
    return getpeereid(fd, &euid, &egid) == 0 && euid == geteuid()
  }

  static func connect(path: String, timeoutSeconds: Int) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    try check(fd >= 0, "create socket")
    configureSocket(fd: fd, timeoutSeconds: timeoutSeconds)

    let res = try withSockAddr(path: path) { Darwin.connect(fd, $0, $1) }
    guard res == 0 else {
      let err = errno
      close(fd)
      throw VetroError.ipcError(
        "could not connect to Vetro at \(path): \(POSIXIO.errorString(err))"
      )
    }
    guard verifySameUserPeer(fd: fd) else {
      close(fd)
      throw VetroError.ipcError("server peer UID does not match current user")
    }
    return fd
  }

  static func isListening(socketPath: String) -> Bool {
    guard let fd = try? connect(path: socketPath, timeoutSeconds: 1) else {
      return false
    }
    close(fd)
    return true
  }

  static func readLineWithRemainder(
    fd: Int32,
    maxBytes: Int,
    timeoutSeconds: Int = IPCConstants.ioTimeoutSeconds
  ) throws -> (line: Data, remainder: Data) {
    var accumulated = Data()
    var chunk = [UInt8](repeating: 0, count: 4_096)
    let deadline =
      timeoutSeconds > 0
      ? Date().addingTimeInterval(TimeInterval(timeoutSeconds)) : nil

    func appendCapped(_ slice: ArraySlice<UInt8>) throws {
      guard accumulated.count + slice.count <= maxBytes else {
        throw VetroError.ipcError(
          "IPC payload exceeds maximum size of \(maxBytes) bytes"
        )
      }
      accumulated.append(contentsOf: slice)
    }

    while true {
      if let deadline {
        let rem = deadline.timeIntervalSinceNow
        guard rem > 0 else {
          throw VetroError.ipcError("timed out waiting for IPC message")
        }
        let ms = Int32(min(Int(Int32.max), max(1, Int(ceil(rem * 1_000)))))
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&pfd, 1, ms)
        if ready < 0 {
          if errno == EINTR { continue }
          try check(false, "socket poll")
        }
        guard ready > 0 else {
          throw VetroError.ipcError("timed out waiting for IPC message")
        }
      }

      let n = POSIXIO.read(fd: fd, into: &chunk)
      if n < 0 {
        if errno == EINTR { continue }
        if errno == EAGAIN || errno == EWOULDBLOCK {
          throw VetroError.ipcError("timed out waiting for IPC message")
        }
        try check(false, "socket read")
      }
      if n == 0 { return (accumulated, Data()) }

      if let nl = chunk[0..<n].firstIndex(of: 0x0A) {
        try appendCapped(chunk[0..<nl])
        return (accumulated, nl + 1 < n ? Data(chunk[(nl + 1)..<n]) : Data())
      }
      try appendCapped(chunk[0..<n])
    }
  }

  static func writeLine(fd: Int32, data: Data) throws {
    var payload = data
    payload.append(0x0A)
    let err = POSIXIO.writeAll(fd: fd, payload)
    try check(err == 0, "socket write failed", code: err)
  }
}
