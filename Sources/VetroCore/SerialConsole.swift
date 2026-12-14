import Darwin
import Foundation
import Synchronization
import Virtualization

/// Local POSIX PTY backing a VM's Virtio serial console (`hvc0`).
public final class SerialConsole: @unchecked Sendable {
  private static let maxBufferedBytes = 4_096

  private struct ConsoleState: ~Copyable {
    var readSource: DispatchSourceRead?
    var isReserved = false
    var attachedClientFD: Int32 = -1
    var recentOutput = Data()
    var isClosed = false
  }

  private let masterFD: Int32
  private let masterHandle: FileHandle
  private let readHandle: FileHandle
  private let writeHandle: FileHandle
  private let drainQueue = DispatchQueue(
    label: "com.vetro.serial.drain",
    qos: .userInteractive
  )
  private let state = Mutex(ConsoleState())

  internal let slavePath: String

  public init() throws {
    let master = posix_openpt(O_RDWR | O_NOCTTY)
    try POSIXIO.check(master >= 0, "allocate PTY")

    var slave: Int32 = -1
    var ok = false
    defer {
      if !ok {
        if slave >= 0 { Darwin.close(slave) }
        Darwin.close(master)
      }
    }

    try POSIXIO.check(fcntl(master, F_SETFD, FD_CLOEXEC) == 0, "PTY CLOEXEC")
    try POSIXIO.check(grantpt(master) == 0, "grantpt")

    var nameBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
    try POSIXIO.check(
      ptsname_r(master, &nameBuf, nameBuf.count) == 0, "ptsname")
    let resolvedSlavePath = nameBuf.withUnsafeBufferPointer { buf in
      String(cString: buf.baseAddress!)
    }

    // Lock slave PTY to 0600 BEFORE unlockpt() so group `tty` never has access.
    try POSIXIO.check(
      chmod(resolvedSlavePath, S_IRUSR | S_IWUSR) == 0,
      "PTY chmod 0600"
    )
    try POSIXIO.check(unlockpt(master) == 0, "unlockpt")

    slave = open(resolvedSlavePath, O_RDWR | O_NOCTTY | O_CLOEXEC)
    try POSIXIO.check(slave >= 0, "open PTY slave")
    try POSIXIO.check(fchmod(slave, S_IRUSR | S_IWUSR) == 0, "PTY fchmod 0600")

    var raw = termios()
    if tcgetattr(slave, &raw) == 0 {
      cfmakeraw(&raw)
      _ = tcsetattr(slave, TCSANOW, &raw)
    }
    let flags = fcntl(master, F_GETFL)
    if flags >= 0 { _ = fcntl(master, F_SETFL, flags | O_NONBLOCK) }

    let slaveDup = fcntl(slave, F_DUPFD_CLOEXEC, 0)
    try POSIXIO.check(slaveDup >= 0, "dup PTY slave")

    ok = true
    let masterHandle = FileHandle(fileDescriptor: master, closeOnDealloc: true)
    self.slavePath = resolvedSlavePath
    self.masterFD = master
    self.masterHandle = masterHandle
    self.readHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
    self.writeHandle = FileHandle(
      fileDescriptor: slaveDup, closeOnDealloc: true)

    let source = DispatchSource.makeReadSource(
      fileDescriptor: master,
      queue: drainQueue
    )
    source.setEventHandler { [weak self] in self?.drainMaster() }
    // Keep masterHandle alive until readSource finishes cancelling; together
    // with `self.masterHandle`, masterFD closes only after both drainMaster()
    // and all bridgeReservedClient() calls have exited.
    source.setCancelHandler { _ = masterHandle }
    self.state.withLock { $0.readSource = source }
    source.resume()
  }

  deinit { close() }

  public func makeSerialPortConfiguration()
    -> VZVirtioConsoleDeviceSerialPortConfiguration
  {
    let port = VZVirtioConsoleDeviceSerialPortConfiguration()
    port.attachment = VZFileHandleSerialPortAttachment(
      fileHandleForReading: readHandle,
      fileHandleForWriting: writeHandle
    )
    return port
  }

  public func reserveClient() throws {
    try state.withLock { s in
      if s.isClosed { throw VetroError.operation("console is closed") }
      if s.isReserved {
        throw VetroError.operation(
          "another terminal session is already attached")
      }
      s.isReserved = true
    }
  }

  public func releaseReservation() {
    state.withLock { s in if s.attachedClientFD < 0 { s.isReserved = false } }
  }

  public func bridgeReservedClient(fd clientFD: Int32) {
    var activated = false
    drainQueue.sync {
      let initial: Data? = state.withLock { s in
        guard !s.isClosed else {
          s.isReserved = false
          return nil
        }
        s.attachedClientFD = clientFD
        return s.recentOutput
      }
      guard let initial else { return }
      activated = true
      if !initial.isEmpty {
        // Strip stale device queries (DSR/DA) from buffered replay so
        // reconnecting never triggers ghost CPR bursts (e.g. `^[[39;1R`).
        var replaySanitizer = TerminalOutputSanitizer(stripDeviceQueries: true)
        let safe = replaySanitizer.sanitize([UInt8](initial))
        if !safe.isEmpty, POSIXIO.writeAll(fd: clientFD, safe) != 0 {
          detachClient(fd: clientFD)
        }
      }
    }

    defer {
      state.withLock { s in
        if s.attachedClientFD == clientFD { s.attachedClientFD = -1 }
        s.isReserved = false
      }
      drainQueue.sync {}
    }

    guard activated else { return }
    var buf = [UInt8](repeating: 0, count: 4_096)
    while true {
      let n = POSIXIO.read(fd: clientFD, into: &buf)
      if n < 0 {
        if errno == EINTR { continue }
        break
      }
      if n == 0 || state.withLock({ $0.isClosed }) { break }
      if POSIXIO.writeAll(fd: masterFD, buf[0..<n], pollOnWouldBlock: true) != 0
      {
        break
      }
    }
  }

  /// Reserves the console for an in-process client over a `socketpair` and
  /// bridges it on a background queue. Returns the caller's end, which the
  /// caller owns and closes; closing it ends the bridge and the reservation.
  public func attachLocalClient() throws -> Int32 {
    try reserveClient()
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
      let err = POSIXIO.errorString()
      releaseReservation()
      throw VetroError.operation("socketpair failed: \(err)")
    }
    let (bridgeFD, clientFD) = (pair[0], pair[1])
    for fd in pair { IPCSocketIO.configureSocket(fd: fd, timeoutSeconds: 0) }
    IPCSocketIO.setTimeouts(
      fd: bridgeFD,
      receiveSeconds: 0,
      sendSeconds: IPCConstants.consoleWriteTimeoutSeconds
    )
    DispatchQueue.global().async {
      self.bridgeReservedClient(fd: bridgeFD)
      Darwin.close(bridgeFD)
    }
    return clientFD
  }

  public func close() {
    let (clientFD, source): (Int32, DispatchSourceRead?) = state.withLock { s in
      guard !s.isClosed else { return (-1, nil) }
      s.isClosed = true
      s.isReserved = false
      let result = (s.attachedClientFD, s.readSource)
      s.attachedClientFD = -1
      s.readSource = nil
      return result
    }
    if clientFD >= 0 { _ = Darwin.shutdown(clientFD, SHUT_RDWR) }
    source?.cancel()
  }

  internal func writeGuestTestOutput(_ data: Data) {
    try? writeHandle.write(contentsOf: data)
  }

  private func detachClient(fd clientFD: Int32) {
    state.withLock { s in
      if s.attachedClientFD == clientFD { s.attachedClientFD = -1 }
    }
    _ = Darwin.shutdown(clientFD, SHUT_RDWR)
  }

  private func drainMaster() {
    var buf = [UInt8](repeating: 0, count: 4_096)
    while true {
      let n = POSIXIO.read(fd: masterFD, into: &buf)
      if n <= 0 { break }
      let slice = buf[0..<n]
      let clientFD: Int32 = state.withLock { s in
        s.recentOutput.append(contentsOf: slice)
        if s.recentOutput.count > Self.maxBufferedBytes {
          s.recentOutput.removeFirst(
            s.recentOutput.count - Self.maxBufferedBytes
          )
          // Avoid starting the ring buffer mid-UTF-8 scalar.
          while let first = s.recentOutput.first, (first & 0xC0) == 0x80 {
            s.recentOutput.removeFirst()
          }
        }
        return s.attachedClientFD
      }
      if clientFD >= 0, POSIXIO.writeAll(fd: clientFD, slice) != 0 {
        detachClient(fd: clientFD)
      }
    }
  }
}
