import Foundation

public enum InferenceTier: String, CaseIterable, Codable, Sendable {
  case onDevice, companion, lan, cloud

  public var displayName: String {
    switch self {
    case .onDevice: "On device"
    case .companion: "Companion iPhone"
    case .lan: "Local network"
    case .cloud: "Cloud"
    }
  }
}

public struct ChatMessage: Identifiable, Codable, Equatable, Sendable {
  public enum Role: String, Codable, Sendable {
    case system, user, assistant
  }

  public let id: UUID
  public let role: Role
  public var content: String
  public var reasoning: String?

  public init(id: UUID = UUID(), role: Role, content: String, reasoning: String? = nil) {
    self.id = id
    self.role = role
    self.content = content
    self.reasoning = reasoning
  }
}

public struct Conversation: Identifiable, Codable, Equatable, Sendable {
  public let id: UUID
  public var title: String
  public var messages: [ChatMessage]

  public init(id: UUID = UUID(), title: String = "New chat", messages: [ChatMessage] = []) {
    self.id = id
    self.title = title
    self.messages = messages
  }
}

public struct InferenceRequest: Codable, Equatable, Sendable {
  public let messages: [ChatMessage]
  /// Limits selection of on-device providers. Remote providers use their configured model.
  public let preferredLocalModelID: String?
  public let contextLength: Int?
  public let maxOutputTokens: Int?

  public init(
    messages: [ChatMessage],
    preferredLocalModelID: String? = nil,
    contextLength: Int? = nil,
    maxOutputTokens: Int? = nil
  ) {
    self.messages = messages
    self.preferredLocalModelID = preferredLocalModelID
    self.contextLength = contextLength
    self.maxOutputTokens = maxOutputTokens
  }

  public func validate() throws {
    guard messages.last?.role == .user,
      messages.allSatisfy({ !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    else {
      throw InferenceError.invalidRequest(
        "Provide a nonempty conversation ending with a user message.")
    }
    if let contextLength, contextLength <= 0 {
      throw InferenceError.invalidRequest("Context length must be positive.")
    }
    if let maxOutputTokens, maxOutputTokens <= 0 || maxOutputTokens >= (contextLength ?? Int.max) {
      throw InferenceError.invalidRequest(
        "The output limit must be positive and fit within the context.")
    }
  }
}

public enum InferenceStreamEvent: Codable, Equatable, Sendable {
  case token(String)
  case reasoning(String)
  case usage(TokenUsage)
  case finished(FinishReason)
}

public struct TokenUsage: Codable, Equatable, Sendable {
  public let inputTokens: Int
  public let outputTokens: Int

  public init(inputTokens: Int, outputTokens: Int) {
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
  }
}

public enum FinishReason: Codable, Equatable, Sendable {
  case stop, length, contentFilter, toolCalls
  case other(String)
}

public enum ProviderAvailability: Equatable, Sendable {
  case available
  case unavailable(reason: String)
}

public enum InferenceError: LocalizedError, Equatable, Sendable {
  case invalidRequest(String)
  case invalidResponse(String)
  case localOnlyUnavailable([RoutingAttempt])
  case noAvailableProvider([RoutingAttempt])
  case providerUnavailable(id: String, reason: String)
  case httpError(statusCode: Int)
  case serverError(code: String?)

  public var errorDescription: String? {
    switch self {
    case .invalidRequest(let detail), .invalidResponse(let detail): detail
    case .localOnlyUnavailable(let attempts):
      Self.describe(
        "Local Only could not find an available on-device, companion, or LAN provider.", attempts)
    case .noAvailableProvider(let attempts):
      Self.describe("No provider is available for this route.", attempts)
    case .providerUnavailable(let id, let reason): "\(id): \(reason)"
    case .httpError(let statusCode): "The inference endpoint returned HTTP \(statusCode)."
    case .serverError(let code):
      "The inference endpoint reported an error\(code.map { " (\($0))" } ?? "")."
    }
  }

  private static func describe(_ summary: String, _ attempts: [RoutingAttempt]) -> String {
    ([summary] + attempts.map { "\($0.providerID): \($0.reason)" }).joined(separator: "\n")
  }
}

public typealias InferenceStream = AsyncThrowingStream<InferenceStreamEvent, Error>

public protocol LLMProvider: Sendable {
  var id: String { get }
  var displayName: String { get }
  var tier: InferenceTier { get }
  var supportedPlatforms: Set<ApplePlatform> { get }
  var model: ModelDescriptor? { get }
  var isModelResident: Bool { get async }

  func availability(for capability: DeviceCapability) async -> ProviderAvailability
  func availability(for request: InferenceRequest, on capability: DeviceCapability) async
    -> ProviderAvailability
  func stream(_ request: InferenceRequest) -> InferenceStream
}

extension LLMProvider {
  public var model: ModelDescriptor? { nil }
  public var isModelResident: Bool { get async { false } }

  public func availability(for request: InferenceRequest, on capability: DeviceCapability) async
    -> ProviderAvailability
  {
    await availability(for: capability)
  }
}

/// Binds the lifetime of an asynchronous producer to its stream consumer.
public func makeInferenceStream(
  _ produce: @escaping @Sendable (InferenceStream.Continuation) async throws -> Void
) -> InferenceStream {
  InferenceStream { continuation in
    let producer = Task {
      do {
        try await produce(continuation)
        try Task.checkCancellation()
        continuation.finish()
      } catch {
        continuation.finish(throwing: error)
      }
    }
    continuation.onTermination = { _ in producer.cancel() }
  }
}

/// Flushes adjacent deltas at a display-friendly cadence, including partial output on failure.
public func consumeInferenceBatches(
  _ stream: InferenceStream,
  apply: @escaping @Sendable ([InferenceStreamEvent]) async -> Void
) async throws {
  let buffer = InferenceDeltaBuffer()
  try await withThrowingTaskGroup(of: Void.self) { group in
    group.addTask {
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
        let batch = await buffer.drain()
        if !batch.isEmpty { await apply(batch) }
      }
    }
    let result: Result<Void, any Error>
    do {
      for try await event in stream {
        await buffer.append(event)
        try Task.checkCancellation()
      }
      result = .success(())
    } catch {
      result = .failure(error)
    }
    group.cancelAll()
    try await group.waitForAll()
    let pending = await buffer.drain()
    if !pending.isEmpty { await apply(pending) }
    try result.get()
  }
}

private actor InferenceDeltaBuffer {
  private var events: [InferenceStreamEvent] = []
  private var text = ""
  private var reasoning = ""

  func append(_ event: InferenceStreamEvent) {
    switch event {
    case .token(let delta):
      if !reasoning.isEmpty {
        events.append(.reasoning(reasoning))
        reasoning = ""
      }
      text += delta
    case .reasoning(let delta):
      if !text.isEmpty {
        events.append(.token(text))
        text = ""
      }
      reasoning += delta
    case .usage, .finished:
      flushDeltas()
      events.append(event)
    }
  }

  func drain() -> [InferenceStreamEvent] {
    flushDeltas()
    let pending = events
    events = []
    return pending
  }

  private func flushDeltas() {
    if !text.isEmpty { events.append(.token(text)) }
    if !reasoning.isEmpty { events.append(.reasoning(reasoning)) }
    text = ""
    reasoning = ""
  }
}
