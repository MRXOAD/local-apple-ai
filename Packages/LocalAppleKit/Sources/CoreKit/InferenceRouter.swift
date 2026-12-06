public enum RoutingPolicy: Hashable, Sendable {
  case preferLocal, localOnly, preferLAN, cloudOnly
  case explicit(String)
}

public struct RoutingAttempt: Equatable, Sendable {
  public let providerID: String
  public let reason: String

  public init(providerID: String, reason: String) {
    self.providerID = providerID
    self.reason = reason
  }
}

public struct RoutingDecision: Sendable {
  public let provider: any LLMProvider
  public let reason: String
  public let fallbackTrace: [RoutingAttempt]
}

public struct InferenceRouter: Sendable {
  private let providers: [any LLMProvider]
  private let memoryPolicy: MemoryBudgetPolicy

  public init(providers: [any LLMProvider], memoryPolicy: MemoryBudgetPolicy = MemoryBudgetPolicy())
  {
    self.providers = providers
    self.memoryPolicy = memoryPolicy
  }

  public func route(
    _ request: InferenceRequest,
    policy: RoutingPolicy,
    capability: DeviceCapability
  ) async throws -> RoutingDecision {
    try request.validate()
    try Task.checkCancellation()

    if case .explicit(let id) = policy {
      guard let provider = providers.first(where: { $0.id == id }) else {
        throw InferenceError.providerUnavailable(id: id, reason: "Unknown provider.")
      }
      if let rejection = try await rejection(of: provider, for: request, on: capability) {
        throw InferenceError.providerUnavailable(id: id, reason: rejection)
      }
      return RoutingDecision(
        provider: provider, reason: "Provider selected explicitly.", fallbackTrace: [])
    }

    var trace: [RoutingAttempt] = []
    for tier in tiers(for: policy, platform: capability.platform) {
      let candidates = providers.filter { $0.tier == tier }
      if candidates.isEmpty {
        trace.append(
          RoutingAttempt(providerID: tier.displayName, reason: "No provider configured."))
      }
      for provider in candidates {
        if let rejection = try await rejection(of: provider, for: request, on: capability) {
          trace.append(RoutingAttempt(providerID: provider.id, reason: rejection))
          continue
        }
        return RoutingDecision(
          provider: provider,
          reason:
            "\(tier.displayName) is the highest-priority available route under the selected policy.",
          fallbackTrace: trace
        )
      }
    }
    if policy == .localOnly { throw InferenceError.localOnlyUnavailable(trace) }
    throw InferenceError.noAvailableProvider(trace)
  }

  private func rejection(
    of provider: any LLMProvider,
    for request: InferenceRequest,
    on device: DeviceCapability
  ) async throws -> String? {
    guard provider.supportedPlatforms.contains(device.platform) else {
      return "Unsupported on \(device.platform.rawValue)."
    }
    if provider.tier == .lan, provider.lanEndpoint.map(LocalNetworkAddress.isLANEndpoint) != true {
      return "A LAN provider requires a local or private-network endpoint."
    }
    var admissionDevice = device
    if provider.tier == .onDevice {
      guard let model = provider.model, model.tier == .onDevice else {
        return "The provider has no on-device model budget metadata."
      }
      if let preferredID = request.preferredLocalModelID, model.id != preferredID {
        return "The requested local model is not served by this provider."
      }
      let resident =
        if device.availableProcessMemoryBytes != nil {
          await provider.isModelResident
        } else {
          false
        }
      if !resident, device.availableProcessMemoryBytes != nil {
        admissionDevice = await device.creditingReleasableMemory(
          provider.releasableModelMemoryBytes)
      }
      if let reason = memoryPolicy.rejectionReason(
        for: model, on: admissionDevice, request: request, modelIsResident: resident)
      {
        return reason
      }
    }
    let availability = await provider.availability(for: request, on: admissionDevice)
    try Task.checkCancellation()
    if case .unavailable(let reason) = availability { return reason }
    return nil
  }

  private func tiers(for policy: RoutingPolicy, platform: ApplePlatform) -> [InferenceTier] {
    let local: [InferenceTier] =
      platform == .watchOS ? [.onDevice, .companion] : [.onDevice, .lan]
    switch policy {
    case .preferLocal: return local + [.cloud]
    case .localOnly: return local
    case .preferLAN: return [.lan] + local.filter { $0 != .lan } + [.cloud]
    case .cloudOnly: return [.cloud]
    case .explicit: return []
    }
  }
}
