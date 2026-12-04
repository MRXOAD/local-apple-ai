import CoreKit
import LocalEngineKit
import Testing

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
}

private actor TestBackend: LocalInferenceBackend {
  nonisolated let id: String
  nonisolated var displayName: String { id }
  nonisolated let supportedPlatforms: Set<ApplePlatform> = Set(ApplePlatform.allCases)
  nonisolated let model: ModelDescriptor?
  nonisolated let holdsStream: Bool
  private(set) var loadedModelID: String?
  private(set) var unloadReasons: [UnloadReason] = []

  init(id: String, holdsStream: Bool = false) {
    self.id = id
    self.holdsStream = holdsStream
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

  func unload(reason: UnloadReason) {
    loadedModelID = nil
    unloadReasons.append(reason)
  }

  private func load() { loadedModelID = id }
}
