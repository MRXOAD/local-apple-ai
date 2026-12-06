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
  private var eviction: Task<Void, Never>?
  private var evictionEpoch: UInt64 = 0
  private let readCapability: (@Sendable () -> DeviceCapability)?

  public init(readCapability: (@Sendable () -> DeviceCapability)? = nil) {
    self.readCapability = readCapability
  }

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
    evictionEpoch &+= 1
    await beginEviction(reason: reason).value
  }

  private func beginEviction(reason: UnloadReason) -> Task<Void, Never> {
    if let eviction { return eviction }
    let activeGeneration = generation
    let backend = resident
    activeGeneration?.cancel()
    resident = nil
    let task = Task {
      _ = await activeGeneration?.result
      await backend?.unload(reason: reason)
      eviction = nil
    }
    eviction = task
    return task
  }

  private var busy: Bool { running || eviction != nil }

  private func releasableModelMemoryBytes(for backend: any LocalInferenceBackend) async -> UInt64 {
    guard !busy, let resident, resident.id != backend.id,
      let footprint = resident.estimatedFootprintMB, footprint > 0
    else { return 0 }
    let epoch = evictionEpoch
    guard let loadedID = await resident.loadedModelID, loadedID == resident.model?.id,
      !busy, epoch == evictionEpoch, self.resident?.id == resident.id
    else { return 0 }
    let (bytes, overflow) = UInt64(footprint).multipliedReportingOverflow(by: 1_048_576)
    return overflow ? 0 : bytes
  }

  private func availability(
    of backend: any LocalInferenceBackend, for request: InferenceRequest?,
    on capability: DeviceCapability
  ) async -> ProviderAvailability {
    guard !busy else { return .unavailable(reason: "The local engine is busy.") }
    let epoch = evictionEpoch
    let result: ProviderAvailability
    if let request {
      result = await backend.availability(for: request, on: capability)
    } else {
      result = await backend.availability(for: capability)
    }
    guard epoch == evictionEpoch else {
      return .unavailable(reason: "The local engine was unloaded during admission.")
    }
    return busy ? .unavailable(reason: "The local engine is busy.") : result
  }

  private func run(
    _ backend: any LocalInferenceBackend,
    request: InferenceRequest,
    into continuation: InferenceStream.Continuation
  ) async throws {
    try Task.checkCancellation()
    guard !busy else {
      throw InferenceError.providerUnavailable(id: backend.id, reason: "The local engine is busy.")
    }
    running = true
    defer { running = false }

    let epoch = evictionEpoch
    let switchingModels = resident.map { $0.id != backend.id } == true
    if switchingModels {
      await beginEviction(reason: .modelSwitch).value
    }
    try Task.checkCancellation()
    guard epoch == evictionEpoch else { throw CancellationError() }
    if switchingModels, let device = readCapability?() ?? backend.currentCapability,
      let model = backend.model
    {
      if let reason = MemoryBudgetPolicy().rejectionReason(for: model, on: device, request: request)
      {
        throw InferenceError.providerUnavailable(id: backend.id, reason: reason)
      }
    }
    resident = backend

    let task = Task {
      try Task.checkCancellation()
      try await backend.stream(request).forward(to: continuation)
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

    var isModelResident: Bool {
      get async { await backend.isModelResident }
    }

    var releasableModelMemoryBytes: UInt64 {
      get async { await registry.releasableModelMemoryBytes(for: backend) }
    }

    func availability(for capability: DeviceCapability) async -> ProviderAvailability {
      await registry.availability(of: backend, for: nil, on: capability)
    }

    func availability(for request: InferenceRequest, on capability: DeviceCapability) async
      -> ProviderAvailability
    {
      await registry.availability(of: backend, for: request, on: capability)
    }

    func stream(_ request: InferenceRequest) -> InferenceStream {
      makeInferenceStream { continuation in
        try await registry.run(backend, request: request, into: continuation)
      }
    }
  }
}
