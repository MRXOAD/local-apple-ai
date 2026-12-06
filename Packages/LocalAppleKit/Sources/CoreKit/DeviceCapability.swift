import Foundation

#if os(iOS) || os(tvOS) || os(watchOS)
  import os
#endif

#if canImport(Metal) && !os(watchOS)
  import Metal
#endif

public enum ApplePlatform: String, CaseIterable, Codable, Sendable {
  case iOS, iPadOS, macOS, tvOS, watchOS
}

public struct DeviceCapability: Equatable, Sendable {
  public let platform: ApplePlatform
  public let physicalMemoryBytes: UInt64
  public let availableProcessMemoryBytes: UInt64?
  public let supportsFoundationModels: Bool
  public let supportsMetal: Bool
  public let allowExperimentalWatchLocal: Bool

  public init(
    platform: ApplePlatform,
    physicalMemoryBytes: UInt64,
    availableProcessMemoryBytes: UInt64? = nil,
    supportsFoundationModels: Bool = false,
    supportsMetal: Bool = false,
    allowExperimentalWatchLocal: Bool = false
  ) {
    self.platform = platform
    self.physicalMemoryBytes = physicalMemoryBytes
    self.availableProcessMemoryBytes = availableProcessMemoryBytes
    self.supportsFoundationModels = supportsFoundationModels
    self.supportsMetal = supportsMetal
    self.allowExperimentalWatchLocal = allowExperimentalWatchLocal
  }

  func creditingReleasableMemory(_ bytes: UInt64) -> Self {
    guard let availableProcessMemoryBytes, bytes > 0 else { return self }
    let (headroom, overflow) = availableProcessMemoryBytes.addingReportingOverflow(bytes)
    return Self(
      platform: platform, physicalMemoryBytes: physicalMemoryBytes,
      availableProcessMemoryBytes: overflow ? .max : headroom,
      supportsFoundationModels: supportsFoundationModels, supportsMetal: supportsMetal,
      allowExperimentalWatchLocal: allowExperimentalWatchLocal)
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
    #if os(iOS) || os(tvOS) || os(watchOS)
      let headroom: UInt64? = UInt64(os_proc_available_memory())
    #else
      let headroom: UInt64? = nil
    #endif
    return Self(
      platform: platform,
      physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
      availableProcessMemoryBytes: headroom,
      supportsFoundationModels: supportsFoundationModels,
      supportsMetal: supportsMetal,
      allowExperimentalWatchLocal: allowExperimentalWatchLocal
    )
  }
}
