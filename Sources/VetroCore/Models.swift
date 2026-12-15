import Foundation
import Virtualization

/// Single source of truth for the Vetro release version.
public enum VetroVersion: Sendable {
  public static let current = "0.0.1"

  public static var docsURL: String {
    "https://github.com/ziggy42/vetro/blob/v\(current)/docs/README.md"
  }
}

internal let bytesPerGiB: UInt64 = 1_073_741_824

/// Network connectivity policy for a virtual machine.
public enum NetworkMode: String, Codable, Sendable, CaseIterable, Hashable {
  case nat
  case none

  public var displayName: String {
    self == .nat ? "NAT" : "Isolated (No Network)"
  }
  public var isIsolated: Bool { self == .none }
}

/// Host directory explicitly shared with a guest via VirtioFS.
public struct SharedFolderConfig: Identifiable, Codable, Sendable, Hashable {
  public var id: UUID
  public var hostPath: String
  public var mountTag: String
  public var readOnly: Bool

  public init(
    id: UUID = UUID(),
    hostPath: String,
    mountTag: String,
    readOnly: Bool = true
  ) {
    self.id = id
    self.hostPath = hostPath
    self.mountTag = mountTag
    self.readOnly = readOnly
  }
}

/// Security-first isolation settings for a virtual machine.
public struct VMSecurityConfig: Codable, Sendable, Hashable {
  public var clipboardSharing: Bool
  public var microphoneEnabled: Bool
  public var audioOutputEnabled: Bool
  public var networkMode: NetworkMode
  public var sharedFolders: [SharedFolderConfig]

  public init(
    clipboardSharing: Bool = false,
    microphoneEnabled: Bool = false,
    audioOutputEnabled: Bool = true,
    networkMode: NetworkMode = .nat,
    sharedFolders: [SharedFolderConfig] = []
  ) {
    self.clipboardSharing = clipboardSharing
    self.microphoneEnabled = microphoneEnabled
    self.audioOutputEnabled = audioOutputEnabled
    self.networkMode = networkMode
    self.sharedFolders = sharedFolders
  }

  /// Standard secure defaults: clipboard, mic, and folders all OFF.
  public static let `default` = VMSecurityConfig()
  public var hasSharedFolders: Bool { !sharedFolders.isEmpty }
}

/// Hardware resource limits reported by the host Mac.
public struct HostResources: Sendable, Hashable {
  public let minCPUs: Int
  public let maxCPUs: Int
  public let recommendedCPUs: Int
  public let minMemoryGiB: Int
  public let maxMemoryGiB: Int
  public let recommendedMemoryGiB: Int

  private static let cached: HostResources = {
    let info = ProcessInfo.processInfo
    let minCPU = max(1, VZVirtualMachineConfiguration.minimumAllowedCPUCount)
    let maxCPU = max(
      minCPU,
      min(
        VZVirtualMachineConfiguration.maximumAllowedCPUCount,
        info.processorCount)
    )
    let recCPU = min(
      maxCPU, max(minCPU, min(4, max(2, info.processorCount / 2))))

    let physGiB = max(1, Int(info.physicalMemory / bytesPerGiB))
    let minMem = max(
      1,
      Int(
        (VZVirtualMachineConfiguration.minimumAllowedMemorySize + bytesPerGiB
          - 1)
          / bytesPerGiB
      )
    )
    let fwMax = Int(
      VZVirtualMachineConfiguration.maximumAllowedMemorySize / bytesPerGiB
    )
    let maxMem = max(minMem, min(fwMax, physGiB > 4 ? physGiB - 2 : physGiB))
    let recMem = min(maxMem, max(minMem, min(4, physGiB / 2)))

    return HostResources(
      minCPUs: minCPU,
      maxCPUs: maxCPU,
      recommendedCPUs: recCPU,
      minMemoryGiB: minMem,
      maxMemoryGiB: maxMem,
      recommendedMemoryGiB: recMem
    )
  }()

  public static func current() -> HostResources { cached }
}

/// Persistent configuration for a single virtual machine.
public struct VMConfig: Identifiable, Codable, Sendable, Hashable {
  public var id: UUID
  public var name: String
  public var emoji: String
  public var cpuCount: Int
  public var memoryGiB: Int
  public var diskSizeGiB: Int
  public var displayWidth: Int
  public var displayHeight: Int
  public var isoPath: String?
  public var security: VMSecurityConfig
  public var createdAt: Date
  public var lastStartedAt: Date?
  public var machineIdentifierData: Data?
  public var macAddress: String?

  public init(
    id: UUID = UUID(),
    name: String,
    emoji: String = "🐧",
    cpuCount: Int,
    memoryGiB: Int,
    diskSizeGiB: Int = 40,
    displayWidth: Int = 1_680,
    displayHeight: Int = 1_050,
    isoPath: String? = nil,
    security: VMSecurityConfig = .default,
    createdAt: Date = Date(),
    lastStartedAt: Date? = nil,
    machineIdentifierData: Data? = nil,
    macAddress: String? = nil
  ) {
    self.id = id
    self.name = name
    self.emoji = emoji
    self.cpuCount = cpuCount
    self.memoryGiB = memoryGiB
    self.diskSizeGiB = diskSizeGiB
    self.displayWidth = displayWidth
    self.displayHeight = displayHeight
    self.isoPath = isoPath
    self.security = security
    self.createdAt = createdAt
    self.lastStartedAt = lastStartedAt
    self.machineIdentifierData = machineIdentifierData
    self.macAddress = macAddress
  }

  /// Creates a new configuration using host-safe defaults and secure posture.
  public static func makeDefault(
    name: String = "Ubuntu Desktop",
    emoji: String = "🐧",
    isoPath: String? = nil
  ) -> VMConfig {
    let host = HostResources.current()
    return VMConfig(
      name: name,
      emoji: emoji,
      cpuCount: host.recommendedCPUs,
      memoryGiB: host.recommendedMemoryGiB,
      isoPath: isoPath
    )
  }
}

/// Lifecycle state of a virtual machine runtime.
public enum VMState: String, Codable, Sendable, Hashable {
  case stopped, starting, running, pausing, paused, resuming, stopping, error
  /// Off, with the guest's memory saved to disk so it resumes where it left
  /// off. Shown to people as plain "Paused".
  case saved

  /// `true` while a live machine instance exists (holding the VM lock).
  public var isActive: Bool { ![.stopped, .saved, .error].contains(self) }
  /// Paused in memory or saved to disk: either way Resume continues it.
  /// Holds the machine's disk: live, or saved to resume later. Hardware
  /// settings and duplicating wait until it is shut down.
  public var isBusy: Bool { isActive || self == .saved }

  public var isPaused: Bool { self == .paused || self == .saved }
  public var isTransitioning: Bool {
    [.starting, .pausing, .resuming, .stopping].contains(self)
  }
  /// Label for people: saved reads as paused, transitions end in "…".
  public var displayName: String {
    switch self {
    case .stopped: "Stopped"
    case .starting: "Starting…"
    case .running: "Running"
    case .pausing: "Pausing…"
    case .paused, .saved: "Paused"
    case .resuming: "Resuming…"
    case .stopping: "Stopping…"
    case .error: "Error"
    }
  }
}

/// Typed errors surfaced by VetroCore operations.
public enum VetroError: LocalizedError, Sendable, Equatable {
  case validation(String)
  case unsupportedArchitecture(String)
  case ambiguousVMName(String)
  case alreadyRunning(String)
  case ipcError(String)
  case operation(String)
  /// Another process holds the lock of the machine with this name.
  case inUse(String)

  public var errorDescription: String? {
    switch self {
    case .validation(let msg), .unsupportedArchitecture(let msg),
      .alreadyRunning(let msg), .operation(let msg):
      return msg
    case .ambiguousVMName(let name):
      return "Multiple virtual machines match '\(name)'; specify a UUID instead"
    case .ipcError(let msg):
      return "IPC error: \(msg)"
    case .inUse(let name):
      return "\(name) is in use by another process"
    }
  }
}
