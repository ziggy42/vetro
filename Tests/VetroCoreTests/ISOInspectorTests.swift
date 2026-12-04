import Foundation
import Testing
import VetroCore

@Suite("ISO Architecture Inspector")
struct ISOInspectorTests {
  /// Builds a minimal ISO 9660 header containing only the Primary Volume
  /// Descriptor magic ("CD001" at offset 32769) and 32-byte Volume Identifier
  /// (at offset 32808).
  private func makePVDFixture(volumeID: String) -> Data {
    var image = [UInt8](repeating: 0, count: 32_768 + 72)
    image[32_768] = 1
    for (i, byte) in "CD001".utf8.enumerated() {
      image[32_769 + i] = byte
    }
    let volBytes = Array(volumeID.utf8.prefix(32))
    for i in 0..<32 {
      image[32_808 + i] = i < volBytes.count ? volBytes[i] : 0x20
    }
    return Data(image)
  }

  @Test func detectsARM64FromVolumeID() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-iso-arm64-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("linux.iso")
    try makePVDFixture(volumeID: "Ubuntu 26.04.1 LTS arm64").write(to: url)

    #expect(ISOInspector.detectArchitecture(at: url) == .arm64)
    try ISOInspector.validateArchitecture(at: url)
    _ = try SecurityValidator.validateISOPath(url.path)
  }

  @Test func rejectsX64FromVolumeID() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-iso-x64-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("linux.iso")
    try makePVDFixture(volumeID: "Ubuntu 24.04.1 LTS amd64").write(to: url)

    #expect(ISOInspector.detectArchitecture(at: url) == .x64)
    do {
      _ = try SecurityValidator.validateISOPath(url.path)
      Issue.record("Expected x86_64 ISO to be rejected")
    } catch VetroError.unsupportedArchitecture(let message) {
      #expect(message.contains("x86_64"))
      #expect(message.contains("ARM64"))
    }
  }

  @Test func rejects32BitX86FromVolumeID() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-iso-x86-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("legacy.iso")
    try makePVDFixture(volumeID: "Debian 12 i386").write(to: url)

    #expect(ISOInspector.detectArchitecture(at: url) == .x86)
    #expect(throws: VetroError.self) {
      try ISOInspector.validateArchitecture(at: url)
    }
  }

  @Test func allowsAmbiguousAndMultiArchImages() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-iso-ambig-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: dir) }

    let customURL = dir.appendingPathComponent("custom.iso")
    try makePVDFixture(volumeID: "MY_CUSTOM_OS").write(to: customURL)
    #expect(ISOInspector.detectArchitecture(at: customURL) == .unknown)
    try ISOInspector.validateArchitecture(at: customURL)

    let multiURL = dir.appendingPathComponent("multi.iso")
    try makePVDFixture(volumeID: "LINUX_AARCH64_X86_64").write(to: multiURL)
    #expect(ISOInspector.detectArchitecture(at: multiURL) == .arm64)
    try ISOInspector.validateArchitecture(at: multiURL)
  }

  @Test func fallsBackToFilenameAndHandlesShortFilesSafely() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vetro-iso-short-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: dir) }

    // Empty file with neutral name -> unknown, allowed cleanly.
    let emptyURL = dir.appendingPathComponent("empty.iso")
    try Data().write(to: emptyURL)
    #expect(ISOInspector.detectArchitecture(at: emptyURL) == .unknown)
    try ISOInspector.validateArchitecture(at: emptyURL)

    // Short non-ISO file with amd64 filename hint -> rejected.
    let amd64URL = dir.appendingPathComponent("ubuntu-24.04-desktop-amd64.iso")
    try Data(repeating: 0, count: 128).write(to: amd64URL)
    #expect(ISOInspector.detectArchitecture(at: amd64URL) == .x64)
    #expect(throws: VetroError.self) {
      try ISOInspector.validateArchitecture(at: amd64URL)
    }

    // Short non-ISO file with i686 filename hint -> rejected.
    let i686URL = dir.appendingPathComponent("alpine-standard-i686.iso")
    try Data(repeating: 0, count: 128).write(to: i686URL)
    #expect(ISOInspector.detectArchitecture(at: i686URL) == .x86)
    #expect(throws: VetroError.self) {
      try ISOInspector.validateArchitecture(at: i686URL)
    }

    // Short non-ISO file with arm64 filename hint -> allowed.
    let arm64URL = dir.appendingPathComponent("debian-12-arm64.iso")
    try Data(repeating: 0, count: 128).write(to: arm64URL)
    #expect(ISOInspector.detectArchitecture(at: arm64URL) == .arm64)
    try ISOInspector.validateArchitecture(at: arm64URL)
  }

  @Test func realUbuntuARM64ISOPassesInspection() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let isoURL = repoRoot.appendingPathComponent(
      ".vetro/isos/ubuntu-26.04.1-desktop-arm64.iso"
    )
    guard FileManager.default.fileExists(atPath: isoURL.path) else {
      return
    }
    #expect(ISOInspector.detectArchitecture(at: isoURL) == .arm64)
    try ISOInspector.validateArchitecture(at: isoURL)
    _ = try SecurityValidator.validateISOPath(isoURL.path)
  }
}
