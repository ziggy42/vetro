import Darwin
import Foundation

/// Shared low-level POSIX I/O primitives used across VetroCore and VetroCLI.
public enum POSIXIO: Sendable {
  public static func errorString(_ code: Int32 = errno) -> String {
    String(cString: strerror(code))
  }

  /// Throws `VetroError.operation` with POSIX `errno` detail when `ok` is false.
  static func check(_ ok: Bool, _ label: String, code: Int32 = errno) throws {
    guard ok else {
      throw VetroError.operation("\(label): \(errorString(code))")
    }
  }

  /// Returns remaining poll milliseconds (`1...Int32.max`) until `deadline`,
  /// or `nil` once the deadline has elapsed.
  static func remainingMilliseconds(
    until deadline: ContinuousClock.Instant
  ) -> Int32? {
    let rem = deadline - .now
    guard rem > .zero else { return nil }
    let ms =
      rem.components.seconds * 1_000
      + rem.components.attoseconds / 1_000_000_000_000_000
    return Int32(min(Int64(Int32.max), max(1, ms)))
  }

  /// Reads up to `buffer.count` bytes from `fd` into `buffer`.
  public static func read(fd: Int32, into buffer: inout [UInt8]) -> Int {
    buffer.withUnsafeMutableBytes { raw in
      guard let base = raw.baseAddress else { return -1 }
      return Darwin.read(fd, base, raw.count)
    }
  }

  /// Writes all bytes to `fd`, retrying on `EINTR` and optionally polling for
  /// `POLLOUT` on non-blocking descriptors. Returns `0` or a POSIX error code.
  public static func writeAll<B: ContiguousBytes>(
    fd: Int32,
    _ bytes: B,
    pollOnWouldBlock: Bool = false
  ) -> Int32 {
    bytes.withUnsafeBytes { buffer in
      guard let base = buffer.baseAddress, !buffer.isEmpty else { return 0 }
      var written = 0
      while written < buffer.count {
        let n = Darwin.write(
          fd,
          base.advanced(by: written),
          buffer.count - written
        )
        if n < 0 {
          let err = errno
          if err == EINTR { continue }
          if pollOnWouldBlock && (err == EAGAIN || err == EWOULDBLOCK) {
            let deadline = ContinuousClock.now + .seconds(1)
            while true {
              guard let ms = remainingMilliseconds(until: deadline) else {
                return ETIMEDOUT
              }
              var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
              let ready = Darwin.poll(&pfd, 1, ms)
              if ready < 0 {
                if errno == EINTR { continue }
                return errno
              }
              if ready == 0 { return ETIMEDOUT }
              break
            }
            continue
          }
          return err
        }
        if n == 0 { return EPIPE }
        written += n
      }
      return 0
    }
  }

  /// Reads a regular file safely with `O_NONBLOCK | O_CLOEXEC` (and optional
  /// `O_NOFOLLOW`), verifying `S_IFREG` and enforcing `maxBytes`.
  public static func readRegularFile(
    at path: String,
    maxBytes: Int,
    noFollow: Bool = true
  ) throws -> Data {
    let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0)
    let fd = open(path, flags)
    try check(fd >= 0, "open \(path)")
    defer { Darwin.close(fd) }

    var info = stat()
    try check(fstat(fd, &info) == 0, "stat \(path)")
    guard (info.st_mode & S_IFMT) == S_IFREG else {
      throw VetroError.operation("refusing to read non-regular file")
    }
    guard info.st_size >= 0, info.st_size <= off_t(maxBytes) else {
      throw VetroError.operation("file exceeds maximum allowed size")
    }

    var data = Data()
    var buf = [UInt8](repeating: 0, count: 8_192)
    while true {
      let n = read(fd: fd, into: &buf)
      if n < 0 {
        if errno == EINTR { continue }
        try check(false, "read \(path)")
      }
      if n == 0 { return data }
      guard data.count + n <= maxBytes else {
        throw VetroError.operation("file exceeds maximum allowed size")
      }
      data.append(contentsOf: buf[0..<n])
    }
  }
}

/// Owns a file descriptor, closing it on scope exit unless ownership is
/// handed off with `release()`. A negative descriptor is never closed.
struct OwnedFD: ~Copyable {
  let raw: Int32

  init(_ raw: Int32) { self.raw = raw }

  consuming func release() -> Int32 {
    let fd = raw
    discard self
    return fd
  }

  deinit { if raw >= 0 { Darwin.close(raw) } }
}
