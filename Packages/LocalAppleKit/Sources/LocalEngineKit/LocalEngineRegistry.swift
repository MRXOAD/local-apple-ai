import CoreKit

public actor LocalEngineRegistry {
  public struct LoadedModel: Equatable, Sendable {
    public let id: String
    public let backendName: String
    public let estimatedFootprintMB: Int?
  }

  private var backends: [any LocalInferenceBackend] = []
  private var resident: (any LocalInferenceBackend)?
  private var generation: Task<Void, Error>?
  private var running = false
  private var evicting = false
  private var evictionEpoch: UInt64 = 0

  public init() {}

  public func register(_ backend: any LocalInferenceBackend) throws {
    guard backend.tier == .onDevice, backend.model?.tier == .onDevice else {
      throw InferenceError.invalidRequest("Register an on-device backend with model metadata.")
    }
    guard !backends.contains(where: { $0.id == backend.id }) else {
      throw InferenceError.invalidRequest("A backend with ID \(backend.id) is already registered.")
    }
    backends.append(backend)
  }

  public func providers() -> [any LLMProvider] {
    backends.map { ManagedProvider(backend: $0, registry: self) }
  }

  public func loadedModel() async -> LoadedModel? {
    guard let backend = resident, let id = await backend.loadedModelID, resident?.id == backend.id
    else {
      return nil
    }
    return LoadedModel(
      id: id, backendName: backend.displayName, estimatedFootprintMB: backend.estimatedFootprintMB)
  }

  public func unloadIfNeeded(reason: UnloadReason) async {
    guard !evicting else { return }
    evicting = true
    evictionEpoch &+= 1
    defer { evicting = false }

    let activeGeneration = generation
    activeGeneration?.cancel()
    _ = await activeGeneration?.result
    let backend = resident
    resident = nil
    await backend?.unload(reason: reason)
  }

  private func run(
    _ backend: any LocalInferenceBackend,
    request: InferenceRequest,
    into continuation: InferenceStream.Continuation
  ) async throws {
    try Task.checkCancellation()
    guard !running, !evicting else {
      throw InferenceError.providerUnavailable(id: backend.id, reason: "The local engine is busy.")
    }
    running = true
    defer { running = false }

    let epoch = evictionEpoch
    if let previous = resident, previous.id != backend.id {
      resident = nil
      await previous.unload(reason: .modelSwitch)
    }
    try Task.checkCancellation()
    guard epoch == evictionEpoch else { throw CancellationError() }
    resident = backend

    let task = Task {
      for try await event in backend.stream(request) {
        try Task.checkCancellation()
        continuation.yield(event)
      }
      try Task.checkCancellation()
    }
    generation = task
    defer { generation = nil }
    try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }

  private struct ManagedProvider: LLMProvider {
    let backend: any LocalInferenceBackend
    let registry: LocalEngineRegistry

    var id: String { backend.id }
    var displayName: String { backend.displayName }
    var tier: InferenceTier { backend.tier }
    var supportedPlatforms: Set<ApplePlatform> { backend.supportedPlatforms }
    var model: ModelDescriptor? { backend.model }

    func availability(for capability: DeviceCapability) async -> ProviderAvailability {
      await backend.availability(for: capability)
    }

    func availability(for request: InferenceRequest, on capability: DeviceCapability) async
      -> ProviderAvailability
    {
      await backend.availability(for: request, on: capability)
    }

    func stream(_ request: InferenceRequest) -> InferenceStream {
      makeInferenceStream { continuation in
        try await registry.run(backend, request: request, into: continuation)
      }
    }
  }
}
