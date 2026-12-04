import CoreKit

public protocol CompanionRelayTransport: Sendable {
  func availability() async -> ProviderAvailability
  func stream(_ request: InferenceRequest) -> InferenceStream
}

public struct CompanionRelayProvider: LLMProvider {
  public let id = "companion-iphone"
  public let displayName = "Paired iPhone"
  public let tier: InferenceTier = .companion
  public let supportedPlatforms: Set<ApplePlatform> = [.watchOS]

  private let transport: any CompanionRelayTransport

  public init(transport: any CompanionRelayTransport) { self.transport = transport }

  public func availability(for capability: DeviceCapability) async -> ProviderAvailability {
    guard supportedPlatforms.contains(capability.platform) else {
      return .unavailable(reason: "This relay is for Apple Watch.")
    }
    return await transport.availability()
  }

  public func stream(_ request: InferenceRequest) -> InferenceStream { transport.stream(request) }
}
