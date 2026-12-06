import CloudProviderKit
import CoreKit
import Foundation
import LocalEngineKit
import SharedUI
import Testing

@MainActor
struct ChatViewModelTests {
  private let device = DeviceCapability(platform: .macOS, physicalMemoryBytes: 16_000_000_000)

  @Test func cancellationKeepsTheUserMessageAndReceivedReasoning() async throws {
    let (events, continuation) = InferenceStream.makeStream()
    defer { continuation.finish() }
    let chat = start(events)
    continuation.yield(.reasoning("Partial"))
    try await waitUntil { chat.messages.last?.reasoning == "Partial" }
    chat.cancel()
    try await waitUntil { !chat.isGenerating }
    #expect(chat.messages.map(\.role) == [.user, .assistant])
    #expect(chat.messages.first?.content == "Hello")
    #expect(chat.messages.last?.reasoning == "Partial")
    #expect(chat.messages.last?.content == "")
    #expect(chat.errorMessage == nil)
  }

  @Test func anErrorFlushesPendingReasoningAndKeepsTheUserMessage() async throws {
    let (events, continuation) = InferenceStream.makeStream()
    let chat = start(events)
    continuation.yield(.reasoning("First"))
    continuation.yield(.reasoning(" second"))
    continuation.finish(throwing: InferenceError.invalidResponse("Stream failed."))
    try await waitUntil { !chat.isGenerating }
    #expect(chat.messages.map(\.role) == [.user, .assistant])
    #expect(chat.messages.first?.content == "Hello")
    #expect(chat.messages.last?.reasoning == "First second")
    #expect(chat.errorMessage == "Stream failed.")
  }

  @Test(arguments: [true, false])
  func whitespaceOutputAfterCancellationOrFailureDoesNotBreakTheNextTurn(_ cancel: Bool)
    async throws
  {
    let (events, continuation) = InferenceStream.makeStream()
    defer { continuation.finish() }
    let chat = start(events)
    continuation.yield(.token("\n\n"))
    try await waitUntil { chat.messages.last?.content == "\n\n" }
    if cancel {
      chat.cancel()
    } else {
      continuation.finish(throwing: InferenceError.invalidResponse("Stream failed."))
    }
    try await waitUntil { !chat.isGenerating }
    #expect(chat.messages.map(\.role) == [.user])
    let followUp = InferenceStream {
      $0.yield(.token("Follow-up reply"))
      $0.finish()
    }
    chat.configure(providers: [StreamProvider(events: followUp)], capability: device)
    chat.draft = "Try again"
    chat.send()
    try await waitUntil { !chat.isGenerating }
    #expect(chat.messages.map(\.content) == ["Hello", "Try again", "Follow-up reply"])
    #expect(chat.errorMessage == nil)
  }

  @Test func recordsUsageAlongsideCoalescedDeltasAndFinishReason() async throws {
    let (events, continuation) = InferenceStream.makeStream()
    let chat = start(events)
    let usage = TokenUsage(inputTokens: 19, outputTokens: 2)
    continuation.yield(.token("One"))
    continuation.yield(.token(" two"))
    continuation.yield(.usage(usage))
    continuation.yield(.finished(.length))
    continuation.finish()
    try await waitUntil { !chat.isGenerating }
    #expect(chat.messages.last?.content == "One two")
    #expect(chat.tokenUsage == usage)
    #expect(chat.finishReason == .length)
    chat.newConversation()
    #expect(chat.tokenUsage == nil)
  }

  @Test func removingTheExplicitEndpointRestoresThePlatformPolicy() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let workspace = ChatWorkspace(
      platform: .tvOS, defaults: defaults, secrets: InMemorySecretStore())
    var endpoint = EndpointSettings(tier: .cloud)
    endpoint.modelID = "test"
    endpoint.requiresAPIKey = false
    try await workspace.saveEndpoint(endpoint, key: "", tier: .cloud)
    workspace.chat.policy = .explicit("cloud")
    try await workspace.removeEndpoint(.cloud)
    #expect(workspace.chat.providerChoices.isEmpty)
    #expect(workspace.chat.policy == .preferLAN)
  }

  @Test func watchLocalToggleUpdatesRoutingAndTheRunningAdapter() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = try #require(ModelCatalog.starter.first { $0.id == "qwen2.5-0.5b-q2" })
    let workspace = ChatWorkspace(
      platform: .watchOS, defaults: defaults, secrets: InMemorySecretStore()
    ) { capability in
      [
        LlamaCppBackendAdapter(
          model: model, capability: capability, driver: WatchDriver(),
          supportedPlatforms: [.watchOS])
      ]
    }
    await workspace.prepare()
    let chat = workspace.chat
    chat.policy = .explicit("gguf/\(model.id)")

    chat.draft = "Check disabled"
    chat.send()
    try await waitUntil { !chat.isGenerating }
    #expect(chat.errorMessage?.contains("Experimental watch inference is off.") == true)

    workspace.setExperimentalWatchLocal(true)
    #expect(workspace.capability.allowExperimentalWatchLocal)
    chat.draft = "Check enabled"
    chat.send()
    try await waitUntil { !chat.isGenerating }
    #expect(chat.routeDecision?.provider.id == "gguf/\(model.id)")
    #expect(chat.messages.last?.content == "Ready")
    #expect(chat.errorMessage == nil)

    workspace.setExperimentalWatchLocal(false)
    chat.draft = "Check disabled again"
    chat.send()
    try await waitUntil { !chat.isGenerating }
    #expect(chat.routeDecision == nil)
    #expect(chat.errorMessage?.contains("Experimental watch inference is off.") == true)
  }

  @Test func preparationMigratesCredentialsAndEndpointEditsCleanUpTheOldAccounts()
    async throws
  {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let oldAccount = "cloud/HTTPS://EXAMPLE.COM/v1/"
    let account = "cloud/https://example.com/v1"
    let nextAccount = "cloud/https://next.example.com/v1"
    let store = InMemorySecretStore(secrets: [oldAccount: "test-key"])
    var endpoint = EndpointSettings(tier: .cloud)
    endpoint.baseURL = "HTTPS://EXAMPLE.COM/v1/"
    endpoint.modelID = "test"
    defaults.set(try JSONEncoder().encode(endpoint), forKey: "endpoint.cloud")
    let workspace = ChatWorkspace(platform: .macOS, defaults: defaults, secrets: store)
    async let first: Void = workspace.prepare()
    async let second: Void = workspace.prepare()
    _ = await (first, second)
    #expect(workspace.startupError == nil)
    #expect(await store.secret(for: oldAccount) == nil)
    #expect(await store.secret(for: account) == "test-key")

    endpoint.baseURL = "https://example.com/v1"
    try await workspace.saveEndpoint(endpoint, key: "", tier: .cloud)
    #expect(await store.secret(for: account) == "test-key")

    endpoint.baseURL = "https://next.example.com/v1/"
    try await workspace.saveEndpoint(endpoint, key: "next-key", tier: .cloud)
    #expect(await store.secret(for: account) == nil)
    #expect(await store.secret(for: nextAccount) == "next-key")

    endpoint.requiresAPIKey = false
    try await workspace.saveEndpoint(endpoint, key: "", tier: .cloud)
    #expect(await store.secret(for: nextAccount) == nil)
  }

  @Test func preparationRetriesAKeychainReadFailureForAnAlreadyNormalizedAccount() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var endpoint = EndpointSettings(tier: .cloud)
    endpoint.modelID = "test"
    defaults.set(try JSONEncoder().encode(endpoint), forKey: "endpoint.cloud")
    let store = TemporarilyLockedStore(account: "cloud/https://api.openai.com/v1")
    let workspace = ChatWorkspace(platform: .tvOS, defaults: defaults, secrets: store)

    await workspace.prepare()
    #expect(workspace.startupError != nil)
    #expect(workspace.chat.providerChoices.isEmpty)
    await store.unlock()
    await workspace.prepare()
    #expect(workspace.startupError == nil)
    #expect(workspace.chat.providerChoices.map(\.id) == ["cloud"])
  }

  @Test func saveEndpointRecoversThePreviousLegacyKeyForTheSameCanonicalAccount() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let legacy = "cloud/HTTPS://EXAMPLE.COM/v1/"
    let account = "cloud/https://example.com/v1"
    let store = InMemorySecretStore()
    var endpoint = EndpointSettings(tier: .cloud)
    endpoint.baseURL = "HTTPS://EXAMPLE.COM/v1/"
    endpoint.modelID = "test"
    defaults.set(try JSONEncoder().encode(endpoint), forKey: "endpoint.cloud")
    let workspace = ChatWorkspace(platform: .tvOS, defaults: defaults, secrets: store)
    await workspace.prepare()
    await store.store("legacy-test-key", for: legacy)
    await store.store("", for: account)

    endpoint.baseURL = "https://example.com/v1"
    try await workspace.saveEndpoint(endpoint, key: "", tier: .cloud)
    #expect(await store.secret(for: account) == "legacy-test-key")
    #expect(await store.secret(for: legacy) == nil)
    #expect(workspace.endpointSettings[.cloud] == endpoint)
  }

  private func start(_ stream: InferenceStream) -> ChatViewModel {
    let chat = ChatViewModel(capability: device, policy: .cloudOnly)
    chat.configure(providers: [StreamProvider(events: stream)], capability: device)
    chat.draft = "Hello"
    chat.send()
    return chat
  }

  private func waitUntil(_ ready: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !ready(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(ready())
  }
}

private actor TemporarilyLockedStore: SecretStore {
  private struct Locked: Error {}
  let account: String
  private var locked = true

  init(account: String) { self.account = account }

  func unlock() { locked = false }
  func secret(for account: String) throws -> String? {
    if locked { throw Locked() }
    return account == self.account ? "test-key" : nil
  }
  func store(_ secret: String, for account: String) {}
  func removeSecret(for account: String) {}
}

private struct StreamProvider: LLMProvider {
  let id = "test"
  let displayName = "Test"
  let tier = InferenceTier.cloud
  let supportedPlatforms: Set<ApplePlatform> = [.macOS]
  let events: InferenceStream

  func availability(for capability: DeviceCapability) async -> ProviderAvailability { .available }
  func stream(_ request: InferenceRequest) -> InferenceStream { events }
}

private struct WatchDriver: LlamaCppRuntimeDriver {
  let kvCacheBytesPerToken = 16_384
  var loadedModelID: String? { nil }

  func stream(_ request: InferenceRequest, policy: GGUFRuntimePolicy) -> InferenceStream {
    InferenceStream {
      $0.yield(.token("Ready"))
      $0.finish()
    }
  }

  func unload(reason: UnloadReason) async {}
}
