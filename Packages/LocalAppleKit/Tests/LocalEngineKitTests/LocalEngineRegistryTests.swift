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
    id: String, holdsStream: Bool = false, waitOnUnload: @escaping @Sendable () async -> Void = {}
  ) {
    self.id = id
    self.holdsStream = holdsStream
    self.waitOnUnload = waitOnUnload
    model = ModelDescriptor(
      id: id, name: id, parameterBillions: 0.5, quantization: .q4,
      estimatedMemoryMB: 350, recommendedContextLength: 2_048, backendKind: .llamaCpp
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
