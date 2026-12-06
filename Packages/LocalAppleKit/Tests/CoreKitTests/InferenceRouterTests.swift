import CoreKit
import Foundation
import Testing

struct InferenceRouterTests {
  private let request = InferenceRequest(messages: [.init(role: .user, content: "Hello")])

  @Test(arguments: [ApplePlatform.iOS, .iPadOS, .macOS])
  func eligibleDesktopAndMobilePreferDevice(_ platform: ApplePlatform) async throws {
    let router = InferenceRouter(providers: [
      Stub(id: "cloud", tier: .cloud), Stub(id: "server", tier: .lan),
      Stub(id: "apple", tier: .onDevice, model: ModelCatalog.appleSystem),
    ])
    let decision = try await router.route(
      request, policy: .preferLocal, capability: device(platform))
    #expect(decision.provider.id == "apple")
    #expect(decision.fallbackTrace.isEmpty)
    #expect(!decision.reason.isEmpty)
  }

  @Test func appleAvailabilityFailureIsIncludedInFallbackTrace() async throws {
    let router = InferenceRouter(providers: [
      Stub(
        id: "apple", tier: .onDevice, model: ModelCatalog.appleSystem,
        result: .unavailable(reason: "Model not ready")),
      Stub(id: "studio", tier: .lan), Stub(id: "cloud", tier: .cloud),
    ])
    let decision = try await router.route(request, policy: .preferLocal, capability: device(.macOS))
    #expect(decision.provider.id == "studio")
    #expect(decision.fallbackTrace == [.init(providerID: "apple", reason: "Model not ready")])
  }

  @Test func watchPrefersPhoneThenCloud() async throws {
    let watch = device(.watchOS, gib: 2)
    let local = Stub(id: "tiny", tier: .onDevice, model: try model("qwen2.5-0.5b-q2"))
    let cloud = Stub(id: "cloud", tier: .cloud)
    let lan = Stub(id: "lan", tier: .lan)
    let phone = Stub(id: "phone", tier: .companion)
    let router = InferenceRouter(providers: [cloud, lan, local, phone])
    let first = try await router.route(request, policy: .preferLocal, capability: watch)
    #expect(first.provider.id == "phone")
    #expect(first.fallbackTrace.first?.reason == "Experimental watch inference is off.")

    let offlinePhone = Stub(
      id: "phone", tier: .companion, result: .unavailable(reason: "Phone unreachable"))
    let fallback = try await InferenceRouter(providers: [cloud, lan, local, offlinePhone]).route(
      request, policy: .preferLocal, capability: watch
    )
    #expect(fallback.provider.id == "cloud")
    #expect(fallback.fallbackTrace.map(\.providerID) == ["tiny", "phone"])
  }

  @Test func watchOptInStillRejectsOversizedModels() async throws {
    let tiny = Stub(id: "tiny", tier: .onDevice, model: try model("qwen2.5-0.5b-q2"))
    let large = Stub(id: "large", tier: .onDevice, model: try model("llama-3.2-3b-q4"))
    let watch = device(.watchOS, gib: 2, experimental: true)
    let decision = try await InferenceRouter(providers: [large, tiny]).route(
      request, policy: .localOnly, capability: watch
    )
    #expect(decision.provider.id == "tiny")
    #expect(decision.fallbackTrace.first?.providerID == "large")
  }

  @Test func televisionFallsBackToLANWhenWeightsOrContextDoNotFit() async throws {
    let model = try model("llama-3.2-3b-q4")
    let router = InferenceRouter(providers: [
      Stub(id: "tv-local", tier: .onDevice, model: model), Stub(id: "studio", tier: .lan),
      Stub(id: "cloud", tier: .cloud),
    ])
    let smallTV = try await router.route(
      request, policy: .preferLocal, capability: device(.tvOS, gib: 4))
    #expect(smallTV.provider.id == "studio")
    #expect(smallTV.fallbackTrace.first?.reason.contains("memory") == true)

    let tv = device(.tvOS, gib: 8)
    let short = try await router.route(request, policy: .preferLocal, capability: tv)
    #expect(short.provider.id == "tv-local")
    let longRequest = InferenceRequest(messages: request.messages, contextLength: 4_096)
    let long = try await router.route(longRequest, policy: .preferLocal, capability: tv)
    #expect(long.provider.id == "studio")
    #expect(long.fallbackTrace.first?.reason.contains("context") == true)
  }

  @Test func localOnlyDoesNotProbeOrSelectCloud() async throws {
    let probes = ProbeCounter()
    let cloud = Stub(id: "cloud", tier: .cloud, probes: probes)
    let router = InferenceRouter(providers: [cloud])
    do {
      _ = try await router.route(request, policy: .localOnly, capability: device(.macOS))
      Issue.record("Selected a provider under Local Only.")
    } catch let InferenceError.localOnlyUnavailable(trace) {
      #expect(!trace.isEmpty)
      #expect(trace.allSatisfy { !$0.providerID.lowercased().contains("cloud") })
    }
    #expect(await probes.count == 0)
  }

  @Test func localOnlyAcceptsLANAndPairedPhone() async throws {
    let router = InferenceRouter(providers: [
      Stub(id: "lan", tier: .lan), Stub(id: "phone", tier: .companion),
    ])
    #expect(
      try await router.route(request, policy: .localOnly, capability: device(.iOS)).provider.id
        == "lan")
    #expect(
      try await router.route(request, policy: .localOnly, capability: device(.watchOS)).provider.id
        == "phone")
  }

  @Test(arguments: ["https://api.openai.com/v1", "http://169.254.169.254/v1"])
  func localOnlyRejectsPublicLANProvidersBeforeProbing(_ endpoint: String) async throws {
    let probes = ProbeCounter()
    let url: URL = try #require(URL(string: endpoint))
    let lan = Stub(id: "lan", tier: .lan, probes: probes, endpoint: url)
    let router = InferenceRouter(providers: [lan])
    do {
      _ = try await router.route(request, policy: .localOnly, capability: device(.macOS))
      Issue.record("Selected a LAN provider with a nonlocal endpoint.")
    } catch let InferenceError.localOnlyUnavailable(trace) {
      #expect(trace.last?.providerID == "lan")
      #expect(trace.last?.reason.contains("private-network") == true)
    }
    #expect(await probes.count == 0)
  }

  @Test func explicitNeverSubstitutesAndStillChecksEligibility() async throws {
    let tvOnly = Stub(id: "tv-server", tier: .lan, supportedPlatforms: [.tvOS])
    let router = InferenceRouter(providers: [tvOnly, Stub(id: "cloud", tier: .cloud)])
    await #expect(
      throws: InferenceError.providerUnavailable(id: "unknown", reason: "Unknown provider.")
    ) {
      try await router.route(request, policy: .explicit("unknown"), capability: device(.macOS))
    }
    await #expect(
      throws: InferenceError.providerUnavailable(id: "tv-server", reason: "Unsupported on macOS.")
    ) {
      try await router.route(request, policy: .explicit("tv-server"), capability: device(.macOS))
    }
    let explicit = try await router.route(
      request, policy: .explicit("tv-server"), capability: device(.tvOS))
    #expect(explicit.provider.id == "tv-server")
  }

  @Test func preferLANAndCloudOnlyRespectTheirPriorities() async throws {
    let router = InferenceRouter(providers: [
      Stub(id: "local", tier: .onDevice, model: ModelCatalog.appleSystem),
      Stub(id: "lan", tier: .lan),
      Stub(id: "cloud", tier: .cloud),
    ])
    #expect(
      try await router.route(request, policy: .preferLAN, capability: device(.iPadOS)).provider.id
        == "lan")
    #expect(
      try await router.route(request, policy: .cloudOnly, capability: device(.iPadOS)).provider.id
        == "cloud")
  }

  @Test func malformedRequestIsRejectedBeforeProbing() async throws {
    let probes = ProbeCounter()
    let router = InferenceRouter(providers: [Stub(id: "cloud", tier: .cloud, probes: probes)])
    let invalid = InferenceRequest(
      messages: request.messages, contextLength: 64, maxOutputTokens: 64)
    await #expect(
      throws: InferenceError.invalidRequest(
        "The output limit must be positive and fit within the context.")
    ) {
      try await router.route(invalid, policy: .cloudOnly, capability: device(.macOS))
    }
    #expect(await probes.count == 0)
  }

  private func device(_ platform: ApplePlatform, gib: UInt64 = 8, experimental: Bool = false)
    -> DeviceCapability
  {
    DeviceCapability(
      platform: platform, physicalMemoryBytes: gib * 1_073_741_824, supportsFoundationModels: true,
      supportsMetal: true, allowExperimentalWatchLocal: experimental
    )
  }

  private func model(_ id: String) throws -> ModelDescriptor {
    try #require(ModelCatalog.starter.first { $0.id == id })
  }
}

private actor ProbeCounter {
  private(set) var count = 0
  func recordProbe() { count += 1 }
}

private struct Stub: LLMProvider {
  let id: String
  var displayName: String { id }
  let tier: InferenceTier
  var model: ModelDescriptor?
  var supportedPlatforms: Set<ApplePlatform> = Set(ApplePlatform.allCases)
  var result: ProviderAvailability = .available
  var probes: ProbeCounter?
  var endpoint: URL? = URL(string: "http://studio.local/v1")
  var lanEndpoint: URL? { tier == .lan ? endpoint : nil }

  func availability(for capability: DeviceCapability) async -> ProviderAvailability {
    await probes?.recordProbe()
    return result
  }

  func stream(_ request: InferenceRequest) -> InferenceStream { InferenceStream { $0.finish() } }
}
