import Foundation

/// Stateful streaming sanitizer for untrusted guest serial console output.
///
/// Always strips dangerous terminal escape sequences (OSC 52/1337, DCS, APC,
/// PM, SOS, CSI XTWINOPS `...t`, DECID, and ENQ) across chunk boundaries while
/// preserving valid UTF-8 and standard SGR/cursor/screen CSI sequences.
///
/// When `stripDeviceQueries` is `true` (used for replaying buffered output on
/// console attach), also strips CSI DSR (`...n`) and CSI DA (`...c`) so stale
/// buffered probes cannot trigger unsolicited terminal replies on reconnect,
/// while live sessions (`stripDeviceQueries: false`) allow `\e[6n` so `agetty`
/// and `resize` can detect the real terminal dimensions.
public struct TerminalOutputSanitizer: Sendable {
  private static let maxCSIBufferBytes = 64
  private static let maxSkippedStringBytes = 64 * 1_024

  private enum State: Sendable {
    case normal
    case escape
    case utf8C2
    case csi([UInt8])
    case skipString(sawEsc: Bool, sawC2: Bool, skipped: Int)
  }

  public let stripDeviceQueries: Bool
  private var state: State = .normal
  private var utf8Remaining = 0

  public init(stripDeviceQueries: Bool = false) {
    self.stripDeviceQueries = stripDeviceQueries
  }

  public mutating func sanitize(_ input: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(input.count)
    for byte in input {
      switch state {
      case .normal: handleNormal(byte, into: &out)
      case .escape: handleEscape(byte, into: &out)
      case .utf8C2: handleUTF8C2(byte, into: &out)
      case .csi(var buf): handleCSI(byte, buffer: &buf, into: &out)
      case .skipString(let sawEsc, let sawC2, let skipped):
        handleSkipString(byte, sawEsc: sawEsc, sawC2: sawC2, skipped: skipped)
      }
    }
    return out
  }

  private static func isC1StringIntroducer(_ byte: UInt8) -> Bool {
    byte == 0x90 || byte == 0x98 || byte == 0x9D || byte == 0x9E || byte == 0x9F
  }

  private mutating func handleNormal(_ byte: UInt8, into out: inout [UInt8]) {
    if utf8Remaining > 0 {
      if (byte & 0xC0) == 0x80 {
        out.append(byte)
        utf8Remaining -= 1
        return
      }
      utf8Remaining = 0
    }

    switch byte {
    case 0x1B:
      state = .escape
    case 0x05, 0x9C:  // ENQ, stray C1 ST
      break
    case 0xC2:
      // Hold 0xC2 until the continuation byte arrives so UTF-8 2-byte C1
      // controls (0xC2 0x80..0x9F) cannot bypass 8-bit C1 filtering.
      state = .utf8C2
    case 0xC3...0xDF:
      utf8Remaining = 1
      out.append(byte)
    case 0xE0...0xEF:
      utf8Remaining = 2
      out.append(byte)
    case 0xF0...0xF4:
      utf8Remaining = 3
      out.append(byte)
    case 0x9B:
      state = .csi([])
    case let b where Self.isC1StringIntroducer(b):
      state = .skipString(sawEsc: false, sawC2: false, skipped: 0)
    default:
      out.append(byte)
    }
  }

  private mutating func handleUTF8C2(_ byte: UInt8, into out: inout [UInt8]) {
    switch byte {
    case 0x9B:
      state = .csi([])
    case let b where Self.isC1StringIntroducer(b):
      state = .skipString(sawEsc: false, sawC2: false, skipped: 0)
    case 0x80...0x9F:
      state = .normal
    case 0xA0...0xBF:
      state = .normal
      out.append(0xC2)
      out.append(byte)
    default:
      state = .normal
      handleNormal(byte, into: &out)
    }
  }

  private mutating func handleEscape(_ byte: UInt8, into out: inout [UInt8]) {
    switch byte {
    case 0x5B, 0x9B:
      state = .csi([])
    case 0x5D, 0x50, 0x5F, 0x5E, 0x58, 0x90, 0x98, 0x9D, 0x9E, 0x9F:
      state = .skipString(sawEsc: false, sawC2: false, skipped: 0)
    case 0xC2:
      state = .utf8C2
    case 0x9C, 0x5A, 0x05:  // C1 ST, DECID (`ESC Z`), ENQ
      state = .normal
    case 0x1B:
      state = .escape
    default:
      state = .normal
      out.append(0x1B)
      out.append(byte)
    }
  }

  private mutating func handleCSI(
    _ byte: UInt8,
    buffer: inout [UInt8],
    into out: inout [UInt8]
  ) {
    switch byte {
    case 0x20...0x3F:
      if buffer.count < Self.maxCSIBufferBytes {
        buffer.append(byte)
        state = .csi(buffer)
      } else {
        state = .normal
      }
    case 0x40...0x7E:
      state = .normal
      // Always drop XTWINOPS (`...t`). Drop DSR (`...n`) and DA (`...c`) only
      // in replay mode so stale buffered probes don't trigger ghost replies
      // while live `agetty` / `resize` can still measure terminal dimensions.
      if byte == 0x74
        || (stripDeviceQueries && (byte == 0x6E || byte == 0x63))
      {
        return
      }
      out.append(contentsOf: [0x1B, 0x5B])
      out.append(contentsOf: buffer)
      out.append(byte)
    case 0x1B:
      state = .escape
    case 0xC2:
      state = .utf8C2
    case 0x9B:
      state = .csi([])
    case let b where Self.isC1StringIntroducer(b):
      state = .skipString(sawEsc: false, sawC2: false, skipped: 0)
    default:
      state = .normal
    }
  }

  private mutating func handleSkipString(
    _ byte: UInt8,
    sawEsc: Bool,
    sawC2: Bool,
    skipped: Int
  ) {
    let terminated =
      (sawEsc && byte == 0x5C) || (sawC2 && byte == 0x9C) || byte == 0x07
      || byte == 0x9C || byte == 0x18 || byte == 0x1A
      || skipped >= Self.maxSkippedStringBytes
    state =
      terminated
      ? .normal
      : .skipString(
        sawEsc: byte == 0x1B,
        sawC2: byte == 0xC2,
        skipped: skipped + 1
      )
  }
}

/// Stateful detector for interactive console detach sequences:
/// OpenSSH-style `<Enter> ~ .` (or `~.` right after connecting) and `Ctrl-]`
/// (`0x1D`). `~~` at line start forwards a single literal `~`.
public struct ConsoleEscapeDetector: Sendable {
  private enum State: Sendable {
    case atLineStart
    case normal
    case afterTilde
  }

  private var state: State = .atLineStart

  public init() {}

  public mutating func process(
    _ input: some Sequence<UInt8>
  ) -> (forward: [UInt8], detached: Bool) {
    var out: [UInt8] = []
    for byte in input {
      switch state {
      case .normal:
        if byte == 0x1D { return (out, true) }
        out.append(byte)
        if byte == 0x0D || byte == 0x0A { state = .atLineStart }
      case .atLineStart:
        if byte == 0x1D { return (out, true) }
        if byte == 0x7E {
          state = .afterTilde
        } else {
          out.append(byte)
          state = (byte == 0x0D || byte == 0x0A) ? .atLineStart : .normal
        }
      case .afterTilde:
        if byte == 0x2E || byte == 0x1D {
          state = .normal
          return (out, true)
        }
        if byte == 0x7E {
          out.append(0x7E)
          state = .normal
        } else {
          out.append(0x7E)
          out.append(byte)
          state = (byte == 0x0D || byte == 0x0A) ? .atLineStart : .normal
        }
      }
    }
    return (out, false)
  }

  /// Flushes any pending held `~` byte on stdin EOF.
  public mutating func flush() -> [UInt8] {
    guard state == .afterTilde else { return [] }
    state = .normal
    return [0x7E]
  }
}
