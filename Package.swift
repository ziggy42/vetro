// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "Vetro",
  platforms: [
    .macOS(.v26)
  ],
  products: [
    .library(
      name: "VetroCore",
      targets: ["VetroCore"]
    ),
    .executable(
      name: "VetroApp",
      targets: ["VetroApp"]
    ),
    .executable(
      name: "vetro",
      targets: ["VetroCLI"]
    ),
  ],
  targets: [
    .target(
      name: "VetroCore",
      linkerSettings: [
        .linkedFramework("AVFoundation"),
        .linkedFramework("Virtualization"),
      ]
    ),
    .executableTarget(
      name: "VetroApp",
      dependencies: ["VetroCore"],
      linkerSettings: [
        .linkedFramework("AVFoundation"),
        .linkedFramework("Virtualization"),
        .linkedFramework("SwiftUI"),
        .linkedFramework("AppKit"),
      ]
    ),
    .executableTarget(
      name: "VetroCLI",
      dependencies: ["VetroCore"],
      linkerSettings: [
        .linkedFramework("Virtualization")
      ]
    ),
    .testTarget(
      name: "VetroCoreTests",
      dependencies: ["VetroCore", "VetroCLI"]
    ),
  ]
)
