import CoreKit
import Foundation
import LocalEngineKit
import Testing

struct RuntimePolicyTests {
  private let messages = [ChatMessage(role: .user, content: "Hello")]

  @Test func ggufDerivesTvContextFromBothLimits() throws {
    let model = try #require(ModelCatalog.starter.first { $0.id == "qwen2.5-1.5b-q4" })
    let tv = DeviceCapability(platform: .tvOS, physicalMemoryBytes: 4_294_967_296)
    let request = InferenceRequest(messages: messages)
    let limited = try GGUFRuntimePolicy(
      model: model, device: tv, request: request, kvCacheBytesPerToken: 131_072)
    #expect(limited.contextLength == 1_024)
    #expect(limited.kvCacheLimitBytes == 134_217_728)
    let smallKV = try GGUFRuntimePolicy(
      model: model, device: tv, request: request, kvCacheBytesPerToken: 16_384)
    #expect(smallKV.contextLength == 2_048)

    #expect(
      throws: InferenceError.invalidRequest(
        "The GGUF KV budget allows at most 1024 context tokens.")
    ) {
      try GGUFRuntimePolicy(
        model: model, device: tv,
        request: InferenceRequest(messages: messages, contextLength: 1_536),
        kvCacheBytesPerToken: 131_072
      )
    }
  }

  @Test func ggufDerivesWatchContextFromKVPerTokenAndRequiresOptIn() throws {
    let model = try #require(ModelCatalog.starter.first { $0.id == "qwen2.5-0.5b-q2" })
    let enabled = DeviceCapability(
      platform: .watchOS, physicalMemoryBytes: 2_147_483_648, allowExperimentalWatchLocal: true)
    let disabled = DeviceCapability(platform: .watchOS, physicalMemoryBytes: 2_147_483_648)
    let request = InferenceRequest(messages: messages)
    let policy = try GGUFRuntimePolicy(
      model: model, device: enabled, request: request, kvCacheBytesPerToken: 131_072)
    #expect(policy.contextLength == 256)
    #expect(throws: InferenceError.invalidRequest("Experimental watch inference is off.")) {
      try GGUFRuntimePolicy(
        model: model, device: disabled, request: request, kvCacheBytesPerToken: 131_072)
    }
  }

  @Test func tvRouterSkipsGGUFWhenItsDriverCannotFitTheRequestedContext() async throws {
    let model = try #require(ModelCatalog.starter.first { $0.id == "qwen2.5-1.5b-q4" })
    let tv = DeviceCapability(platform: .tvOS, physicalMemoryBytes: 4_294_967_296)
    let registry = LocalEngineRegistry()
    try await registry.register(
      LlamaCppBackendAdapter(model: model, capability: tv, driver: SmallKVDriver()))
    let router = InferenceRouter(providers: await registry.providers() + [LANStub()])
    let request = InferenceRequest(messages: messages, contextLength: 1_536)
    let decision = try await router.route(request, policy: .preferLocal, capability: tv)
    #expect(decision.provider.id == "lan")
    #expect(
      decision.fallbackTrace.first?.reason
        == "The GGUF KV budget allows at most 1024 context tokens.")
  }

  @Test func mlxAdapterPassesBudgetAndStreamsRuntimeEvents() async throws {
    let model = try #require(ModelCatalog.starter.first { $0.backendKind == .mlx })
    let mac = DeviceCapability(
      platform: .macOS, physicalMemoryBytes: 17_179_869_184, supportsMetal: true)
    let budget = MemoryBudgetPolicy().budget(for: mac)
    let recorder = RuntimeRecorder()
    let adapter = MLXBackendAdapter(
      model: model, capability: mac, loadedModelID: { model.id },
      generate: { _, config in
        makeInferenceStream { continuation in
          await recorder.record(config)
          continuation.yield(.token("ready"))
          continuation.yield(.finished(.stop))
        }
      },
      unload: { reason in await recorder.recordUnload(reason) }
    )
    var events: [InferenceStreamEvent] = []
    for try await event in adapter.stream(
      InferenceRequest(messages: messages, contextLength: 1_024))
    { events.append(event) }
    #expect(events == [.token("ready"), .finished(.stop)])
    #expect(await recorder.config?.contextLength == 1_024)
    #expect(await recorder.config?.cacheLimitBytes == budget.mlxCacheLimitBytes)
    await adapter.unload(reason: .background)
    #expect(await recorder.unloadReason == .background)
  }

  @Test func foundationModelsGuardRejectsUnsupportedDevices() async {
    let model = FoundationModelsBackend()
    let watch = DeviceCapability(
      platform: .watchOS, physicalMemoryBytes: 2_147_483_648, supportsFoundationModels: true)
    #expect(
      await model.availability(for: watch)
        == .unavailable(
          reason: "Apple Foundation Models is unavailable on this device or OS version."))
  }
}

private actor RuntimeRecorder {
  var config: MLXMemoryConfiguration?
  var unloadReason: UnloadReason?

  func record(_ config: MLXMemoryConfiguration) { self.config = config }
  func recordUnload(_ reason: UnloadReason) { unloadReason = reason }
}

private struct SmallKVDriver: LlamaCppRuntimeDriver {
  let kvCacheBytesPerToken = 131_072
  var loadedModelID: String? { nil }

  func stream(_ request: InferenceRequest, policy: GGUFRuntimePolicy) -> InferenceStream {
    InferenceStream { $0.finish() }
  }

  func unload(reason: UnloadReason) async {}
}

private struct LANStub: LLMProvider {
  let id = "lan"
  let displayName = "LAN"
  let tier: InferenceTier = .lan
  let supportedPlatforms: Set<ApplePlatform> = [.tvOS]
  let lanEndpoint = URL(string: "http://studio.local/v1")

  func availability(for capability: DeviceCapability) async -> ProviderAvailability { .available }

  func stream(_ request: InferenceRequest) -> InferenceStream { InferenceStream { $0.finish() } }
}
