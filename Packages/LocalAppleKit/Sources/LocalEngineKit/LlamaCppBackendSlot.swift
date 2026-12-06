import CoreKit

/// The driver owns all llama.cpp handles, including cancellation and serialization of C API calls.
public protocol LlamaCppRuntimeDriver: Sendable {
  var loadedModelID: String? { get async }
  /// Upper bound including alignment and all layers of K and V for this GGUF and cache type.
  var kvCacheBytesPerToken: Int { get }

  /// Use `makeInferenceStream` for asynchronous generation so cancellation can drain the driver.
  func stream(_ request: InferenceRequest, policy: GGUFRuntimePolicy) -> InferenceStream
  func unload(reason: UnloadReason) async
}

public struct GGUFRuntimePolicy: Equatable, Sendable {
  public let contextLength: Int
  public let kvCacheLimitBytes: UInt64

  public init(
    model: ModelDescriptor,
    device: DeviceCapability,
    request: InferenceRequest,
    kvCacheBytesPerToken: Int,
    modelIsResident: Bool = false,
    memoryPolicy: MemoryBudgetPolicy = MemoryBudgetPolicy()
  ) throws {
    try request.validate()
    guard model.backendKind == .llamaCpp, model.tier == .onDevice, kvCacheBytesPerToken > 0 else {
      throw InferenceError.invalidRequest(
        "GGUF requires local model metadata and a positive KV byte cost per token.")
    }
    let budget = memoryPolicy.budget(for: device)
    let kvBytes = UInt64(budget.kvCacheLimitMB) * 1_048_576
    let contextCap = min(
      model.recommendedContextLength, budget.maxContextLength,
      Int(clamping: kvBytes / UInt64(kvCacheBytesPerToken))
    )
    let context = request.contextLength ?? contextCap
    let validContext =
      context > 0 && context <= contextCap && (request.maxOutputTokens ?? 0) < context
    let kvAllocation = validContext ? UInt64(context) * UInt64(kvCacheBytesPerToken) : 0
    if let reason = memoryPolicy.rejectionReason(
      for: model, on: device, request: request, modelIsResident: modelIsResident,
      additionalMemoryBytes: kvAllocation)
    {
      throw InferenceError.invalidRequest(reason)
    }
    guard validContext else {
      throw InferenceError.invalidRequest(
        "The GGUF KV budget allows at most \(contextCap) context tokens.")
    }
    contextLength = context
    kvCacheLimitBytes = kvBytes
  }
}

public struct LlamaCppBackendAdapter: LocalInferenceBackend {
  public let id: String
  public let displayName: String
  public let supportedPlatforms: Set<ApplePlatform>
  public var model: ModelDescriptor? { descriptor }
  public var loadedModelID: String? { get async { await driver.loadedModelID } }
  public var currentCapability: DeviceCapability? { capability() }

  private let descriptor: ModelDescriptor
  private let capability: @Sendable () -> DeviceCapability
  private let driver: any LlamaCppRuntimeDriver

  public init(
    model: ModelDescriptor,
    capability: DeviceCapability,
    driver: any LlamaCppRuntimeDriver,
    supportedPlatforms: Set<ApplePlatform> = [.iOS, .iPadOS, .macOS, .tvOS]
  ) {
    self.init(
      model: model, capability: { capability }, driver: driver,
      supportedPlatforms: supportedPlatforms)
  }

  public init(
    model: ModelDescriptor,
    capability: @escaping @Sendable () -> DeviceCapability,
    driver: any LlamaCppRuntimeDriver,
    supportedPlatforms: Set<ApplePlatform> = [.iOS, .iPadOS, .macOS, .tvOS]
  ) {
    id = "gguf/\(model.id)"
    displayName = model.name
    descriptor = model
    self.capability = capability
    self.driver = driver
    self.supportedPlatforms = supportedPlatforms
  }

  public func availability(for capability: DeviceCapability) -> ProviderAvailability {
    guard supportedPlatforms.contains(capability.platform), descriptor.backendKind == .llamaCpp,
      driver.kvCacheBytesPerToken > 0
    else {
      return .unavailable(reason: "A compatible GGUF driver and KV memory estimate are required.")
    }
    return .available
  }

  public func availability(for request: InferenceRequest, on device: DeviceCapability) async
    -> ProviderAvailability
  {
    if case .unavailable(let reason) = availability(for: device) {
      return .unavailable(reason: reason)
    }
    do {
      _ = try await runtimePolicy(for: request, on: device)
      return .available
    } catch {
      return .unavailable(reason: error.localizedDescription)
    }
  }

  public func stream(_ request: InferenceRequest) -> InferenceStream {
    makeInferenceStream { continuation in
      let capability = capability()
      if case .unavailable(let reason) = availability(for: capability) {
        throw InferenceError.providerUnavailable(id: id, reason: reason)
      }
      let policy = try await runtimePolicy(for: request, on: capability)
      try Task.checkCancellation()
      try await driver.stream(request, policy: policy).forward(to: continuation)
    }
  }

  public func unload(reason: UnloadReason) async { await driver.unload(reason: reason) }

  private func runtimePolicy(for request: InferenceRequest, on device: DeviceCapability)
    async throws
    -> GGUFRuntimePolicy
  {
    try GGUFRuntimePolicy(
      model: descriptor, device: device, request: request,
      kvCacheBytesPerToken: driver.kvCacheBytesPerToken,
      modelIsResident: await isModelResident
    )
  }
}
