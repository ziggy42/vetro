import Darwin
import Foundation
import Virtualization

/// Local POSIX PTY backing a VM's Virtio serial console (`hvc0`).
public final class SerialConsole: @unchecked Sendable {
  private static let maxBufferedBytes = 4_096

  private let masterFD: Int32
  private let masterHandle: FileHandle
  private let readHandle: FileHandle
  private let writeHandle: FileHandle
  private let drainQueue = DispatchQueue(
    label: "com.vetro.serial.drain",
    qos: .userInteractive
  )
  private var readSource: DispatchSourceRead?

  private let lock = NSLock()
  private var isReserved = false
  private var attachedClientFD: Int32 = -1
  private var recentOutput = Data()
  private var isClosed = false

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
    let pathBytes = nameBuf[0..<strnlen(nameBuf, nameBuf.count)].map {
      UInt8(bitPattern: $0)
    }
    let resolvedSlavePath = String(decoding: pathBytes, as: UTF8.self)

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
    self.readSource = source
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
    try lock.withLock {
      if isClosed { throw VetroError.operation("console is closed") }
      if isReserved {
        throw VetroError.operation(
          "another terminal session is already attached")
      }
      isReserved = true
    }
  }

  public func releaseReservation() {
    lock.withLock { if attachedClientFD < 0 { isReserved = false } }
  }

  public func bridgeReservedClient(fd clientFD: Int32) {
    var activated = false
    drainQueue.sync {
      let initial: Data? = lock.withLock {
        guard !isClosed else {
          isReserved = false
          return nil
        }
        attachedClientFD = clientFD
        return recentOutput
      }
      guard let initial else { return }
      activated = true
      if !initial.isEmpty, POSIXIO.writeAll(fd: clientFD, initial) != 0 {
        _ = Darwin.shutdown(clientFD, SHUT_RDWR)
      }
    }

    defer {
      lock.withLock {
        if attachedClientFD == clientFD { attachedClientFD = -1 }
        isReserved = false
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
      if n == 0 || lock.withLock({ isClosed }) { break }
      if POSIXIO.writeAll(fd: masterFD, buf[0..<n], pollOnWouldBlock: true) != 0
      {
        break
      }
    }
  }

  public func close() {
    let (clientFD, source): (Int32, DispatchSourceRead?) = lock.withLock {
      guard !isClosed else { return (-1, nil) }
      isClosed = true
      isReserved = false
      let result = (attachedClientFD, readSource)
      attachedClientFD = -1
      readSource = nil
      return result
    }
    if clientFD >= 0 { _ = Darwin.shutdown(clientFD, SHUT_RDWR) }
    source?.cancel()
  }

  internal func writeGuestTestOutput(_ data: Data) {
    try? writeHandle.write(contentsOf: data)
  }

  private func drainMaster() {
    var buf = [UInt8](repeating: 0, count: 4_096)
    while true {
      let n = POSIXIO.read(fd: masterFD, into: &buf)
      if n <= 0 { break }
      let slice = buf[0..<n]
      let clientFD: Int32 = lock.withLock {
        recentOutput.append(contentsOf: slice)
        if recentOutput.count > Self.maxBufferedBytes {
          recentOutput.removeFirst(recentOutput.count - Self.maxBufferedBytes)
        }
        return attachedClientFD
      }
      if clientFD >= 0, POSIXIO.writeAll(fd: clientFD, slice) != 0 {
        _ = Darwin.shutdown(clientFD, SHUT_RDWR)
      }
    }
  }
}
