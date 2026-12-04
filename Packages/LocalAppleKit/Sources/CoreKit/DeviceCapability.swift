import Foundation

#if canImport(Metal) && !os(watchOS)
  import Metal
#endif

public enum ApplePlatform: String, CaseIterable, Codable, Sendable {
  case iOS, iPadOS, macOS, tvOS, watchOS
}

public struct DeviceCapability: Equatable, Sendable {
  public let platform: ApplePlatform
  public let physicalMemoryBytes: UInt64
  public let supportsFoundationModels: Bool
  public let supportsMetal: Bool
  public let allowExperimentalWatchLocal: Bool

  public init(
    platform: ApplePlatform,
    physicalMemoryBytes: UInt64,
    supportsFoundationModels: Bool = false,
    supportsMetal: Bool = false,
    allowExperimentalWatchLocal: Bool = false
  ) {
    self.platform = platform
    self.physicalMemoryBytes = physicalMemoryBytes
    self.supportsFoundationModels = supportsFoundationModels
    self.supportsMetal = supportsMetal
    self.allowExperimentalWatchLocal = allowExperimentalWatchLocal
  }

  public static func current(
    platform: ApplePlatform,
    supportsFoundationModels: Bool = false,
    allowExperimentalWatchLocal: Bool = false
  ) -> Self {
    #if canImport(Metal) && !os(watchOS)
      let supportsMetal = MTLCreateSystemDefaultDevice() != nil
    #else
      let supportsMetal = false
    #endif
    return Self(
      platform: platform,
      physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
      supportsFoundationModels: supportsFoundationModels,
      supportsMetal: supportsMetal,
      allowExperimentalWatchLocal: allowExperimentalWatchLocal
    )
  }
}
