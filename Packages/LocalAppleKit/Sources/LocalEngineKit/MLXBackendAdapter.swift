import CoreKit

public struct MLXMemoryConfiguration: Equatable, Sendable {
  public let cacheLimitBytes: Int
  public let contextLength: Int

  public init(budget: MemoryBudget, model: ModelDescriptor, request: InferenceRequest) {
    cacheLimitBytes = budget.mlxCacheLimitBytes
    contextLength =
      request.contextLength ?? min(model.recommendedContextLength, budget.maxContextLength)
  }
}

public struct MLXBackendAdapter: LocalInferenceBackend {
  public let id: String
  public let displayName: String
  public let supportedPlatforms: Set<ApplePlatform> = [.iOS, .iPadOS, .macOS]
  public var model: ModelDescriptor? { descriptor }
  public var loadedModelID: String? { get async { await currentModel() } }
  public var currentCapability: DeviceCapability? { capability() }

  private let descriptor: ModelDescriptor
  private let capability: @Sendable () -> DeviceCapability
  private let policy: MemoryBudgetPolicy
  private let currentModel: @Sendable () async -> String?
  private let generate: @Sendable (InferenceRequest, MLXMemoryConfiguration) -> InferenceStream
  private let release: @Sendable (UnloadReason) async -> Void

  /// Use `makeInferenceStream` for asynchronous generation so cancellation can drain the driver.
  public init(
    model: ModelDescriptor,
    capability: DeviceCapability,
    policy: MemoryBudgetPolicy = MemoryBudgetPolicy(),
    loadedModelID: @escaping @Sendable () async -> String?,
    generate: @escaping @Sendable (InferenceRequest, MLXMemoryConfiguration) -> InferenceStream,
    unload: @escaping @Sendable (UnloadReason) async -> Void
  ) {
    self.init(
      model: model, capability: { capability }, policy: policy, loadedModelID: loadedModelID,
      generate: generate, unload: unload)
  }

  /// Use `makeInferenceStream` for asynchronous generation so cancellation can drain the driver.
  public init(
    model: ModelDescriptor,
    capability: @escaping @Sendable () -> DeviceCapability,
    policy: MemoryBudgetPolicy = MemoryBudgetPolicy(),
    loadedModelID: @escaping @Sendable () async -> String?,
    generate: @escaping @Sendable (InferenceRequest, MLXMemoryConfiguration) -> InferenceStream,
    unload: @escaping @Sendable (UnloadReason) async -> Void
  ) {
    id = "mlx/\(model.id)"
    displayName = model.name
    descriptor = model
    self.capability = capability
    self.policy = policy
    currentModel = loadedModelID
    self.generate = generate
    release = unload
  }

  public func availability(for capability: DeviceCapability) -> ProviderAvailability {
    guard descriptor.backendKind == .mlx, supportedPlatforms.contains(capability.platform),
      capability.supportsMetal, policy.budget(for: capability).mlxCacheLimitBytes > 0
    else { return .unavailable(reason: "MLX needs its own model and a supported Metal device.") }
    return .available
  }

  public func availability(for request: InferenceRequest, on capability: DeviceCapability) async
    -> ProviderAvailability
  {
    if case .unavailable(let reason) = availability(for: capability) {
      return .unavailable(reason: reason)
    }
    let resident = await isModelResident
    let cacheBytes = resident ? 0 : UInt64(policy.budget(for: capability).mlxCacheLimitBytes)
    if let reason = policy.rejectionReason(
      for: descriptor, on: capability, request: request,
      modelIsResident: resident, additionalMemoryBytes: cacheBytes)
    {
      return .unavailable(reason: reason)
    }
    return .available
  }

  public func stream(_ request: InferenceRequest) -> InferenceStream {
    makeInferenceStream { continuation in
      let capability = capability()
      try request.validate()
      if case .unavailable(let reason) = await availability(for: request, on: capability) {
        throw InferenceError.providerUnavailable(id: id, reason: reason)
      }
      let config = MLXMemoryConfiguration(
        budget: policy.budget(for: capability), model: descriptor, request: request)
      try Task.checkCancellation()
      try await generate(request, config).forward(to: continuation)
    }
  }

  public func unload(reason: UnloadReason) async { await release(reason) }
}
