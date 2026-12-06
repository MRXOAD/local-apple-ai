import CoreKit
import LocalEngineKit
import Testing
import os

struct LocalEngineRegistryTests {
  private let request = InferenceRequest(messages: [.init(role: .user, content: "Hello")])

  @Test func registeredModelLoadsAndReleasesUnderMemoryPressure() async throws {
    let registry = LocalEngineRegistry()
    let backend = TestBackend(id: "first")
    try await registry.register(backend)
    let provider = try #require(await registry.providers().first)
    for try await _ in provider.stream(request) {}
    #expect(await registry.loadedModel()?.id == "first")

    await registry.unloadIfNeeded(reason: .memoryPressure)
    #expect(await backend.unloadReasons == [.memoryPressure])
    #expect(await registry.loadedModel() == nil)
  }

  @Test func switchingModelsReleasesTheOldBackend() async throws {
    let registry = LocalEngineRegistry()
    let first = TestBackend(id: "first")
    let second = TestBackend(id: "second")
    try await registry.register(first)
    try await registry.register(second)
    let providers = await registry.providers()
    #expect(providers.map(\.id) == ["first", "second"])
    for provider in providers {
      for try await _ in provider.stream(request) {}
    }
    #expect(await registry.loadedModel()?.id == "second")
    #expect(await first.unloadReasons == [.modelSwitch])

    await registry.unloadIfNeeded(reason: .background)
    #expect(await second.unloadReasons == [.background])
  }

  @Test(arguments: [900, 820])
  func modelSwitchCreditsResidentWeightsAndRechecksLiveHeadroom(_ afterUnloadMB: Int)
    async throws
  {
    let headroomMB = OSAllocatedUnfairLock(initialState: 900)
    let readDevice: @Sendable () -> DeviceCapability = {
      DeviceCapability(
        platform: .iOS, physicalMemoryBytes: 4_096 * 1_048_576,
        availableProcessMemoryBytes: UInt64(headroomMB.withLock { $0 }) * 1_048_576)
    }
    let registry = LocalEngineRegistry(readCapability: readDevice)
    let first = TestBackend(id: "first", estimatedMemoryMB: 800) {
      headroomMB.withLock { $0 = afterUnloadMB }
    }
    let second = TestBackend(id: "second", estimatedMemoryMB: 800)
    try await registry.register(first)
    try await registry.register(second)
    let router = InferenceRouter(providers: await registry.providers())
    let firstRequest = InferenceRequest(messages: request.messages, preferredLocalModelID: "first")
    let firstDecision = try await router.route(
      firstRequest, policy: .localOnly, capability: readDevice())
    for try await _ in firstDecision.provider.stream(firstRequest) {}
    headroomMB.withLock { $0 = 100 }
    let secondRequest = InferenceRequest(
      messages: request.messages, preferredLocalModelID: "second")

    let secondDecision = try await router.route(
      secondRequest, policy: .localOnly, capability: readDevice())
    #expect(secondDecision.provider.id == "second")
    #expect(await first.unloadReasons.isEmpty)
    if afterUnloadMB == 900 {
      for try await _ in secondDecision.provider.stream(secondRequest) {}
      #expect(await registry.loadedModel()?.id == "second")
    } else {
      await #expect(
        throws: InferenceError.providerUnavailable(
          id: "second",
          reason: "There is insufficient process memory headroom to run this model safely.")
      ) {
        for try await _ in secondDecision.provider.stream(secondRequest) {}
      }
      #expect(await second.loadedModelID == nil)
      #expect(await registry.loadedModel() == nil)
    }
    #expect(await first.unloadReasons == [.modelSwitch])
  }

  @Test func evictionCancelsActiveInferenceAndReleasesModel() async throws {
    let registry = LocalEngineRegistry()
    let backend = TestBackend(id: "blocking", holdsStream: true)
    try await registry.register(backend)
    let provider = try #require(await registry.providers().first)
    var iterator = provider.stream(request).makeAsyncIterator()
    #expect(try await iterator.next() == .token("ready"))
    await registry.unloadIfNeeded(reason: .memoryPressure)
    await #expect(throws: CancellationError.self) { try await iterator.next() }
    #expect(await registry.loadedModel() == nil)
    #expect(await backend.unloadReasons == [.memoryPressure])
  }

  @Test(arguments: [BackendKind.mlx, .llamaCpp])
  func evictionDuringAdapterAdmissionPreventsDriverInvocation(_ kind: BackendKind) async throws {
    let admission = CancellationGate()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let unloaded = OSAllocatedUnfairLock(initialState: false)
    let device = DeviceCapability(
      platform: .macOS, physicalMemoryBytes: 16_000_000_000, supportsMetal: true)
    let model = ModelDescriptor(
      id: "paused", name: "Paused", parameterBillions: 0.5, quantization: .q4,
      estimatedMemoryMB: 350, recommendedContextLength: 2_048, backendKind: kind)
    let loadedModelID: @Sendable () async -> String? = {
      await admission.suspend()
      return nil
    }
    let generate: @Sendable () -> InferenceStream = {
      calls.withLock { $0 += 1 }
      return InferenceStream { $0.finish() }
    }
    let unload: @Sendable (UnloadReason) async -> Void = { _ in
      unloaded.withLock { $0 = true }
    }
    let backend: any LocalInferenceBackend =
      if kind == .mlx {
        MLXBackendAdapter(
          model: model, capability: device, loadedModelID: loadedModelID,
          generate: { _, _ in generate() }, unload: unload)
      } else {
        LlamaCppBackendAdapter(
          model: model, capability: device,
          driver: TestLlamaDriver(loaded: loadedModelID, generate: generate, release: unload))
      }
    let registry = LocalEngineRegistry()
    try await registry.register(backend)
    let provider = try #require(await registry.providers().first)
    let inference = Task {
      for try await _ in provider.stream(request) {}
    }
    await admission.waitUntilSuspended()
    let eviction = Task { await registry.unloadIfNeeded(reason: .memoryPressure) }
    for await _ in admission.cancelled.stream { break }
    #expect(!unloaded.withLock { $0 })
    await admission.resume()
    await eviction.value
    await #expect(throws: CancellationError.self) { try await inference.value }
    #expect(unloaded.withLock { $0 })
    #expect(calls.withLock { $0 } == 0)
  }

  @Test func evictionWaitsForDriverCleanupBeforeReleasingTheModel() async throws {
    let cleanup = CancellationGate()
    let driverExited = OSAllocatedUnfairLock(initialState: false)
    let device = DeviceCapability(platform: .macOS, physicalMemoryBytes: 16_000_000_000)
    let model = ModelDescriptor(
      id: "driver", name: "Driver", parameterBillions: 0.5, quantization: .q4,
      estimatedMemoryMB: 350, recommendedContextLength: 2_048, backendKind: .llamaCpp)
    let driver = TestLlamaDriver(
      loaded: { nil },
      generate: {
        makeInferenceStream { continuation in
          continuation.yield(.token("ready"))
          await cleanup.suspend()
          driverExited.withLock { $0 = true }
        }
      },
      release: { _ in #expect(driverExited.withLock { $0 }) })
    let registry = LocalEngineRegistry()
    try await registry.register(
      LlamaCppBackendAdapter(model: model, capability: device, driver: driver))
    let provider = try #require(await registry.providers().first)
    var iterator = provider.stream(request).makeAsyncIterator()
    #expect(try await iterator.next() == .token("ready"))
    await cleanup.waitUntilSuspended()
    let eviction = Task { await registry.unloadIfNeeded(reason: .memoryPressure) }
    for await _ in cleanup.cancelled.stream { break }
    await cleanup.resume()
    await eviction.value
    await #expect(throws: CancellationError.self) { try await iterator.next() }
  }

  @Test func routeAdmissionThatResumesAfterEvictionCannotInvokeTheDriver() async throws {
    let admission = CancellationGate()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let device = DeviceCapability(
      platform: .macOS, physicalMemoryBytes: 16_000_000_000, supportsMetal: true)
    let model = try #require(ModelCatalog.starter.first { $0.backendKind == .mlx })
    let backend = MLXBackendAdapter(
      model: model, capability: device,
      loadedModelID: {
        await admission.suspend()
        return nil
      },
      generate: { _, _ in
        calls.withLock { $0 += 1 }
        return InferenceStream { $0.finish() }
      },
      unload: { _ in })
    let registry = LocalEngineRegistry()
    try await registry.register(backend)
    let router = InferenceRouter(providers: await registry.providers())
    let inference = Task {
      let decision = try await router.route(request, policy: .localOnly, capability: device)
      for try await _ in decision.provider.stream(request) {}
    }
    await admission.waitUntilSuspended()
    await registry.unloadIfNeeded(reason: .memoryPressure)
    await admission.resume()
    await #expect(throws: InferenceError.self) { try await inference.value }
    #expect(calls.withLock { $0 } == 0)
  }

  @Test func duplicateRegistrationIsExplicit() async throws {
    let registry = LocalEngineRegistry()
    let backend = TestBackend(id: "duplicate")
    try await registry.register(backend)
    await #expect(
      throws: InferenceError.invalidRequest("A backend with ID duplicate is already registered.")
    ) {
      try await registry.register(backend)
    }
    #expect(await registry.providers().count == 1)
  }

  @Test func concurrentPressureWaitsForTheSameUnload() async throws {
    let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
    let (started, startedContinuation) = AsyncStream<Void>.makeStream()
    let registry = LocalEngineRegistry()
    let backend = TestBackend(id: "suspended") {
      startedContinuation.yield(())
      for await _ in release { break }
    }
    try await registry.register(backend)
    let provider = try #require(await registry.providers().first)
    for try await _ in provider.stream(request) {}

    let first = Task { await registry.unloadIfNeeded(reason: .memoryPressure) }
    defer { releaseContinuation.finish() }
    var startedIterator = started.makeAsyncIterator()
    _ = await startedIterator.next()

    let secondEntered = AsyncStream<Void>.makeStream()
    let returned = OSAllocatedUnfairLock(initialState: false)
    let second = Task {
      await joinUnload(on: registry, entered: secondEntered.continuation, returned: returned)
    }
    var secondIterator = secondEntered.stream.makeAsyncIterator()
    _ = await secondIterator.next()
    let device = DeviceCapability(platform: .macOS, physicalMemoryBytes: 16_000_000_000)
    #expect(
      await provider.availability(for: request, on: device)
        == .unavailable(reason: "The local engine is busy."))
    #expect(!returned.withLock { $0 })
    #expect(await backend.unloadReasons.isEmpty)

    releaseContinuation.yield(())
    await first.value
    await second.value
    #expect(returned.withLock { $0 })
    #expect(await backend.unloadReasons == [.memoryPressure])
    #expect(await provider.availability(for: request, on: device) == .available)
  }

  private func joinUnload(
    on registry: isolated LocalEngineRegistry,
    entered: AsyncStream<Void>.Continuation,
    returned: OSAllocatedUnfairLock<Bool>
  ) async {
    entered.yield(())
    await registry.unloadIfNeeded(reason: .memoryPressure)
    returned.withLock { $0 = true }
  }
}

private actor CancellationGate {
  nonisolated let cancelled = AsyncStream<Void>.makeStream()
  private let entered = AsyncStream<Void>.makeStream()
  private var continuation: CheckedContinuation<Void, Never>?
  private var didSuspend = false

  func suspend() async {
    guard !didSuspend else { return }
    didSuspend = true
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        self.continuation = continuation
        entered.continuation.yield(())
      }
    } onCancel: {
      cancelled.continuation.yield(())
    }
  }

  func waitUntilSuspended() async {
    for await _ in entered.stream { break }
  }

  func resume() {
    continuation?.resume()
    continuation = nil
  }
}

private struct TestLlamaDriver: LlamaCppRuntimeDriver {
  let kvCacheBytesPerToken = 16_384
  let loaded: @Sendable () async -> String?
  let generate: @Sendable () -> InferenceStream
  let release: @Sendable (UnloadReason) async -> Void

  var loadedModelID: String? { get async { await loaded() } }
  func stream(_ request: InferenceRequest, policy: GGUFRuntimePolicy) -> InferenceStream {
    generate()
  }
  func unload(reason: UnloadReason) async { await release(reason) }
}

private actor TestBackend: LocalInferenceBackend {
  nonisolated let id: String
  nonisolated var displayName: String { id }
  nonisolated let supportedPlatforms: Set<ApplePlatform> = Set(ApplePlatform.allCases)
  nonisolated let model: ModelDescriptor?
  nonisolated let holdsStream: Bool
  let waitOnUnload: @Sendable () async -> Void
  private(set) var loadedModelID: String?
  private(set) var unloadReasons: [UnloadReason] = []

  init(
    id: String, holdsStream: Bool = false, estimatedMemoryMB: Int = 350,
    waitOnUnload: @escaping @Sendable () async -> Void = {}
  ) {
    self.id = id
    self.holdsStream = holdsStream
    self.waitOnUnload = waitOnUnload
    model = ModelDescriptor(
      id: id, name: id, parameterBillions: 0.5, quantization: .q4,
      estimatedMemoryMB: estimatedMemoryMB, recommendedContextLength: 2_048, backendKind: .llamaCpp
    )
  }

  func availability(for capability: DeviceCapability) -> ProviderAvailability { .available }

  nonisolated func stream(_ request: InferenceRequest) -> InferenceStream {
    makeInferenceStream { [self] continuation in
      await load()
      continuation.yield(.token("ready"))
      if holdsStream { try await Task.sleep(for: .seconds(20)) }
      continuation.yield(.finished(.stop))
    }
  }

  func unload(reason: UnloadReason) async {
    await waitOnUnload()
    loadedModelID = nil
    unloadReasons.append(reason)
  }

  private func load() { loadedModelID = id }
}
