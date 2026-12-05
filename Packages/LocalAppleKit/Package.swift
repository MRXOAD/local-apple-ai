// swift-tools-version: 6.0
import PackageDescription

#if os(macOS) && compiler(>=6.4)
  import Foundation

  private func swiftTestingSettings() -> [SwiftSetting] {
    guard let sdk = Context.environment["SDKROOT"] else { return [] }
    let tools = URL(fileURLWithPath: sdk).deletingLastPathComponent().deletingLastPathComponent()
    guard tools.lastPathComponent == "CommandLineTools" else { return [] }
    // Swift Build 6.4 can omit this installed plugin during explicit module compilation.
    let plugin = tools.appendingPathComponent(
      "usr/lib/swift/host/plugins/testing/libTestingMacros.dylib")
    guard FileManager.default.fileExists(atPath: plugin.path) else { return [] }
    return [.unsafeFlags(["-load-plugin-library", plugin.path], .when(platforms: [.macOS]))]
  }

  let testSettings = swiftTestingSettings()
#else
  let testSettings: [SwiftSetting] = []
#endif

let package = Package(
  name: "LocalAppleKit",
  platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17), .watchOS(.v10)],
  products: [
    .library(name: "CoreKit", targets: ["CoreKit"]),
    .library(name: "CloudProviderKit", targets: ["CloudProviderKit"]),
    .library(name: "LocalEngineKit", targets: ["LocalEngineKit"]),
    .library(name: "CompanionSyncKit", targets: ["CompanionSyncKit"]),
    .library(name: "SharedUI", targets: ["SharedUI"]),
  ],
  targets: [
    .target(name: "CoreKit"),
    .target(name: "CloudProviderKit", dependencies: ["CoreKit"]),
    .target(name: "LocalEngineKit", dependencies: ["CoreKit"], exclude: ["README.md"]),
    .target(name: "CompanionSyncKit", dependencies: ["CoreKit"]),
    .target(
      name: "SharedUI",
      dependencies: ["CoreKit", "CloudProviderKit", "LocalEngineKit", "CompanionSyncKit"]),
    .testTarget(name: "CoreKitTests", dependencies: ["CoreKit"], swiftSettings: testSettings),
    .testTarget(
      name: "CloudProviderKitTests", dependencies: ["CloudProviderKit", "CoreKit"],
      swiftSettings: testSettings),
    .testTarget(
      name: "LocalEngineKitTests", dependencies: ["LocalEngineKit", "CoreKit"],
      swiftSettings: testSettings),
    .testTarget(
      name: "CompanionSyncKitTests", dependencies: ["CompanionSyncKit", "CoreKit"],
      swiftSettings: testSettings),
    .testTarget(
      name: "SharedUITests",
      dependencies: ["SharedUI", "CoreKit", "CloudProviderKit", "LocalEngineKit"],
      swiftSettings: testSettings),
  ],
  swiftLanguageModes: [.v6]
)
