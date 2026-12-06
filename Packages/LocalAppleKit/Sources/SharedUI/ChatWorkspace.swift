#if canImport(SwiftUI) && canImport(Security)
  import CloudProviderKit
  import CompanionSyncKit
  import CoreKit
  import Foundation
  import LocalEngineKit
  import Observation
  import SwiftUI
  import os

  public struct EndpointSettings: Codable, Equatable, Sendable {
    public var baseURL: String
    public var modelID: String
    public var style: OpenAIAPIStyle
    public var requiresAPIKey: Bool

    public init(tier: InferenceTier) {
      baseURL = tier == .cloud ? "https://api.openai.com/v1" : ""
      modelID = ""
      style = tier == .cloud ? .responses : .chatCompletions
      requiresAPIKey = tier == .cloud
    }

    fileprivate func parsedURL() throws -> URL {
      guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
        throw InferenceError.invalidRequest("Enter a valid endpoint URL.")
      }
      return url
    }

    fileprivate func account(for tier: InferenceTier, url: URL) -> String {
      guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        return legacyAccount(for: tier, url: url)
      }
      parts.scheme = parts.scheme?.lowercased()
      parts.host = parts.host?.lowercased()
      var path = parts.percentEncodedPath
      while path.last == "/" { path.removeLast() }
      parts.percentEncodedPath = path
      return "\(tier.rawValue)/\(parts.string ?? url.absoluteString)"
    }

    fileprivate func legacyAccount(for tier: InferenceTier, url: URL) -> String {
      "\(tier.rawValue)/\(url.absoluteString)"
    }

    func sendsKeyOverHTTP(tier: InferenceTier) -> Bool {
      tier == .lan && requiresAPIKey && (try? parsedURL().scheme?.lowercased()) == "http"
    }
  }

  @MainActor
  @Observable
  public final class ChatWorkspace {
    public let chat: ChatViewModel
    public let platform: ApplePlatform
    public private(set) var capability: DeviceCapability
    public private(set) var startupError: String?
    public private(set) var loadedModel: LocalEngineRegistry.LoadedModel?
    public private(set) var endpointSettings: [InferenceTier: EndpointSettings] = [:]
    public var memoryBudget: MemoryBudget { MemoryBudgetPolicy().budget(for: capability) }

    @ObservationIgnored private let registry: LocalEngineRegistry
    @ObservationIgnored private let engineSetup: Task<[any LLMProvider], Error>
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let watchLocal: OSAllocatedUnfairLock<Bool>
    @ObservationIgnored private let readCapability: @Sendable () -> DeviceCapability
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var endpointEdits: Set<InferenceTier> = []
    @ObservationIgnored private let httpTransport = URLSessionStreamTransport()
    @ObservationIgnored private var localProviders: [any LLMProvider] = []
    @ObservationIgnored private var endpointProviders: [InferenceTier: OpenAICompatibleProvider] =
      [:]

    #if canImport(WatchConnectivity) && (os(iOS) || os(watchOS))
      @ObservationIgnored private let relay: WatchConnectivityRelay
    #endif
    #if os(macOS)
      @ObservationIgnored private let pressure: any DispatchSourceMemoryPressure
    #endif

    /// The app supplies any optional MLX or GGUF adapters here.
    public init(
      platform: ApplePlatform,
      localBackends: [any LocalInferenceBackend] = [],
      defaults: UserDefaults = .standard,
      secrets: any SecretStore = KeychainSecretStore(service: "LocalAppleAI.inference"),
      makeLocalBackends: (@escaping @Sendable () -> DeviceCapability) ->
        [any LocalInferenceBackend] =
        { _ in [] }
    ) {
      let watchLocal = OSAllocatedUnfairLock(
        initialState: platform == .watchOS && defaults.bool(forKey: "experimentalWatchLocal"))
      let readCapability: @Sendable () -> DeviceCapability = {
        DeviceCapability.current(
          platform: platform,
          supportsFoundationModels: FoundationModelsBackend.supportsCurrentOS,
          allowExperimentalWatchLocal: watchLocal.withLock { $0 }
        )
      }
      let capability = readCapability()
      let backends = localBackends + makeLocalBackends(readCapability)
      let registry = LocalEngineRegistry(readCapability: readCapability)
      let setup = Task {
        if [.iOS, .iPadOS, .macOS].contains(platform) {
          try await registry.register(FoundationModelsBackend())
        }
        for backend in backends { try await registry.register(backend) }
        return await registry.providers()
      }

      self.platform = platform
      self.capability = capability
      self.defaults = defaults
      self.registry = registry
      self.watchLocal = watchLocal
      self.readCapability = readCapability
      engineSetup = setup
      self.secrets = secrets
      chat = ChatViewModel(
        capability: capability, policy: platform == .tvOS ? .preferLAN : .preferLocal,
        readCapability: readCapability)

      #if canImport(WatchConnectivity) && os(iOS)
        relay = WatchConnectivityRelay(
          checkPhone: {
            do {
              let router = InferenceRouter(providers: try await setup.value)
              let probe = InferenceRequest(messages: [
                .init(role: .user, content: "Availability check")
              ])
              _ = try await router.route(probe, policy: .localOnly, capability: readCapability())
              return .available
            } catch {
              return .unavailable(reason: error.localizedDescription)
            }
          },
          handleRequest: { request in
            makeInferenceStream { continuation in
              let router = InferenceRouter(providers: try await setup.value)
              let decision = try await router.route(
                request, policy: .localOnly, capability: readCapability())
              for try await event in decision.provider.stream(request) {
                try Task.checkCancellation()
                continuation.yield(event)
              }
            }
          })
      #elseif canImport(WatchConnectivity) && os(watchOS)
        relay = WatchConnectivityRelay()
      #endif

      #if os(macOS)
        pressure = DispatchSource.makeMemoryPressureSource(
          eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
          Task { @MainActor in await self?.releaseLocalModel(reason: .memoryPressure) }
        }
        pressure.activate()
      #endif
    }

    public func prepare() async {
      if let preparation {
        await preparation.value
        return
      }
      let task = Task {
        await restore()
        if startupError != nil { preparation = nil }
      }
      preparation = task
      await task.value
    }

    private func restore() async {
      var errors: [String] = []
      do {
        localProviders = try await engineSetup.value
      } catch {
        errors.append(error.localizedDescription)
      }
      for tier in [InferenceTier.lan, .cloud] where tier != .lan || platform != .watchOS {
        guard let data = defaults.data(forKey: settingsKey(for: tier)) else { continue }
        do {
          let settings = try JSONDecoder().decode(EndpointSettings.self, from: data)
          endpointSettings[tier] = settings
          let url = try settings.parsedURL()
          let provider = try makeProvider(settings, tier: tier, url: url)
          if settings.requiresAPIKey {
            try await migrateCredential(settings, tier: tier, url: url)
          }
          endpointProviders[tier] = provider
        } catch {
          errors.append("\(tier.displayName) settings: \(error.localizedDescription)")
        }
      }
      startupError = errors.isEmpty ? nil : errors.joined(separator: "\n")
      refreshRoutes()
    }

    public func saveEndpoint(_ input: EndpointSettings, key: String, tier: InferenceTier)
      async throws
    {
      await prepare()
      try Task.checkCancellation()
      try beginEndpointEdit(tier)
      defer { endpointEdits.remove(tier) }
      let url = try input.parsedURL()
      let provider = try makeProvider(input, tier: tier, url: url)
      let data = try JSONEncoder().encode(input)
      let account = input.account(for: tier, url: url)
      let previous = endpointSettings[tier]
      let previousURL = try? previous?.parsedURL()
      let shouldRemovePrevious =
        !input.requiresAPIKey
        || previousURL.map { previous?.account(for: tier, url: $0) != account } == true
      var replacedKey: String?
      if input.requiresAPIKey {
        replacedKey = try await secrets.secret(for: account)
        if key.isEmpty {
          if replacedKey?.isEmpty != false {
            try await migrateCredential(input, tier: tier, url: url)
            if let previous, let previousURL,
              previous.account(for: tier, url: previousURL) == account,
              previous.legacyAccount(for: tier, url: previousURL)
                != input.legacyAccount(for: tier, url: url)
            {
              try await migrateCredential(previous, tier: tier, url: previousURL)
            }
            replacedKey = try await secrets.secret(for: account)
          }
          guard replacedKey?.isEmpty == false else {
            throw InferenceError.invalidRequest("Enter an API key for this endpoint.")
          }
        } else {
          guard key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw InferenceError.invalidRequest("The API key contains invalid characters.")
          }
          try await secrets.store(key, for: account)
        }
      }
      do {
        if shouldRemovePrevious, let previous, let previousURL {
          try await removeCredential(previous, tier: tier, url: previousURL)
        }
      } catch {
        let cleanupError = error
        if input.requiresAPIKey, !key.isEmpty {
          do {
            if let replacedKey {
              try await secrets.store(replacedKey, for: account)
            } else {
              try await secrets.removeSecret(for: account)
            }
          } catch {
            throw InferenceError.invalidRequest(
              "\(cleanupError.localizedDescription)\nCredential rollback failed. \(error.localizedDescription)"
            )
          }
        }
        throw cleanupError
      }
      defaults.set(data, forKey: settingsKey(for: tier))
      endpointProviders[tier] = provider
      endpointSettings[tier] = input
      refreshRoutes()
    }

    public func removeEndpoint(_ tier: InferenceTier) async throws {
      await prepare()
      try Task.checkCancellation()
      try beginEndpointEdit(tier)
      defer { endpointEdits.remove(tier) }
      if let settings = endpointSettings[tier], let url = try? settings.parsedURL() {
        try await removeCredential(settings, tier: tier, url: url)
      }
      defaults.removeObject(forKey: settingsKey(for: tier))
      endpointProviders.removeValue(forKey: tier)
      endpointSettings.removeValue(forKey: tier)
      refreshRoutes()
    }

    private func beginEndpointEdit(_ tier: InferenceTier) throws {
      guard endpointEdits.insert(tier).inserted else {
        throw InferenceError.invalidRequest("This endpoint is already being updated.")
      }
    }

    private func migrateCredential(_ settings: EndpointSettings, tier: InferenceTier, url: URL)
      async throws
    {
      let account = settings.account(for: tier, url: url)
      let legacy = settings.legacyAccount(for: tier, url: url)
      let currentKey = try await secrets.secret(for: account)
      guard account != legacy, let oldKey = try await secrets.secret(for: legacy), !oldKey.isEmpty
      else { return }
      if currentKey?.isEmpty != false {
        try await secrets.store(oldKey, for: account)
      }
      try await secrets.removeSecret(for: legacy)
    }

    private func removeCredential(_ settings: EndpointSettings, tier: InferenceTier, url: URL)
      async throws
    {
      let account = settings.account(for: tier, url: url)
      let legacy = settings.legacyAccount(for: tier, url: url)
      if legacy != account { try await secrets.removeSecret(for: legacy) }
      try await secrets.removeSecret(for: account)
    }

    public func setExperimentalWatchLocal(_ enabled: Bool) {
      guard platform == .watchOS else { return }
      defaults.set(enabled, forKey: "experimentalWatchLocal")
      watchLocal.withLock { $0 = enabled }
      capability = readCapability()
      refreshRoutes()
    }

    public func refreshLoadedModel() async { loadedModel = await registry.loadedModel() }

    public func releaseLocalModel(reason: UnloadReason) async {
      await registry.unloadIfNeeded(reason: reason)
      await refreshLoadedModel()
    }

    private func refreshRoutes() {
      var providers = localProviders
      #if canImport(WatchConnectivity) && os(watchOS)
        providers.append(CompanionRelayProvider(transport: relay))
      #endif
      for tier in [InferenceTier.lan, .cloud] {
        if let provider = endpointProviders[tier] { providers.append(provider) }
      }
      chat.configure(providers: providers, capability: capability)
    }

    private func settingsKey(for tier: InferenceTier) -> String { "endpoint.\(tier.rawValue)" }

    private func makeProvider(_ settings: EndpointSettings, tier: InferenceTier, url: URL) throws
      -> OpenAICompatibleProvider
    {
      try OpenAICompatibleProvider(
        id: tier.rawValue, displayName: url.host ?? tier.displayName, tier: tier, baseURL: url,
        modelID: settings.modelID, style: settings.style,
        secretAccount: settings.requiresAPIKey ? settings.account(for: tier, url: url) : nil,
        secretStore: secrets, transport: httpTransport
      )
    }
  }
#endif
