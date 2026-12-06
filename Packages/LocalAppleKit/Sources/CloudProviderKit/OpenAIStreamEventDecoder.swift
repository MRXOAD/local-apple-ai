import CoreKit
import Foundation

public struct OpenAIStreamEventDecoder: Sendable {
  private let style: OpenAIAPIStyle
  private var chatFinishReason: FinishReason?
  public private(set) var isFinished = false

  public init(style: OpenAIAPIStyle) { self.style = style }

  public mutating func decode(_ event: ServerSentEvent) throws -> [InferenceStreamEvent] {
    guard !isFinished, !event.data.isEmpty else { return [] }
    if style == .chatCompletions, event.data == "[DONE]" {
      isFinished = true
      return [.finished(chatFinishReason ?? .stop)]
    }
    do {
      switch style {
      case .chatCompletions:
        return try decodeChat(JSONDecoder().decode(ChatChunk.self, from: Data(event.data.utf8)))
      case .responses:
        return try decodeResponse(
          JSONDecoder().decode(ResponseEvent.self, from: Data(event.data.utf8)),
          name: event.name
        )
      }
    } catch is DecodingError {
      throw InferenceError.invalidResponse("The endpoint sent a malformed inference event.")
    }
  }

  public mutating func finish() throws -> [InferenceStreamEvent] {
    if isFinished { return [] }
    // Some Chat Completions servers close immediately after the finish reason / usage chunk.
    if style == .chatCompletions, let chatFinishReason {
      isFinished = true
      return [.finished(chatFinishReason)]
    }
    throw InferenceError.invalidResponse("The inference stream closed before a completion event.")
  }

  private mutating func decodeChat(_ chunk: ChatChunk) throws -> [InferenceStreamEvent] {
    if let error = chunk.error { throw InferenceError.serverError(code: error.publicCode) }
    guard chunk.choices != nil || chunk.usage != nil else {
      throw InferenceError.invalidResponse(
        "A Chat Completions event omitted both choices and usage.")
    }
    var events: [InferenceStreamEvent] = []
    // The provider requests one choice. Ignore other indices returned by custom servers.
    if let choice = chunk.choices?.first(where: { ($0.index ?? 0) == 0 }) {
      if let reasoning = choice.delta?.reasoningContent ?? choice.delta?.reasoning,
        !reasoning.isEmpty
      {
        events.append(.reasoning(reasoning))
      }
      if let token = choice.delta?.content ?? choice.delta?.refusal, !token.isEmpty {
        events.append(.token(token))
      }
      if let reason = choice.finishReason { chatFinishReason = Self.finishReason(reason) }
    }
    if let usage = chunk.usage {
      events.append(
        .usage(TokenUsage(inputTokens: usage.promptTokens, outputTokens: usage.completionTokens)))
    }
    return events
  }

  private mutating func decodeResponse(_ event: ResponseEvent, name: String?) throws
    -> [InferenceStreamEvent]
  {
    if let error = event.error ?? event.response?.error {
      throw InferenceError.serverError(code: error.publicCode)
    }
    switch event.type ?? name {
    case "response.output_text.delta", "response.refusal.delta":
      guard let delta = event.delta else { throw Self.missingDelta }
      guard !delta.isEmpty else { return [] }
      return [.token(delta)]
    case "response.reasoning_text.delta", "response.reasoning_summary_text.delta":
      guard let delta = event.delta else { throw Self.missingDelta }
      guard !delta.isEmpty else { return [] }
      return [.reasoning(delta)]
    case "response.completed", "response.incomplete":
      var events: [InferenceStreamEvent] = []
      if let usage = event.response?.usage {
        events.append(
          .usage(TokenUsage(inputTokens: usage.inputTokens, outputTokens: usage.outputTokens)))
      }
      let reason: FinishReason
      if (event.type ?? name) == "response.incomplete" {
        reason = Self.finishReason(event.response?.incompleteDetails?.reason ?? "incomplete")
      } else {
        reason = .stop
      }
      isFinished = true
      events.append(.finished(reason))
      return events
    case "response.failed", "error": throw InferenceError.serverError(code: event.publicCode)
    case nil: throw InferenceError.invalidResponse("A Responses event omitted its type.")
    default: return []  // Lifecycle, tool arguments, and metadata are outside the text stream.
    }
  }

  private static var missingDelta: InferenceError {
    .invalidResponse("A Responses delta event omitted its text.")
  }

  private static func finishReason(_ value: String) -> FinishReason {
    switch value {
    case "stop": .stop
    case "length", "max_output_tokens": .length
    case "content_filter": .contentFilter
    case "tool_calls", "function_call": .toolCalls
    default: .other(value)
    }
  }
}

private struct ServerErrorPayload: Decodable {
  let code: String?

  // Error bodies may include secrets. Only surface documented, non-identifying error codes.
  var publicCode: String? {
    switch code {
    case "invalid_api_key", "model_not_found", "rate_limit_exceeded", "context_length_exceeded",
      "server_error":
      code
    default: nil
    }
  }

  private enum CodingKeys: String, CodingKey { case code }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    code = try? container.decodeIfPresent(String.self, forKey: .code)
  }
}

private struct ChatChunk: Decodable {
  struct Choice: Decodable {
    struct Delta: Decodable {
      let content: String?
      let refusal: String?
      let reasoningContent: String?
      let reasoning: String?

      enum CodingKeys: String, CodingKey {
        case content, refusal, reasoning
        case reasoningContent = "reasoning_content"
      }
    }

    let index: Int?
    let delta: Delta?
    let finishReason: String?

    enum CodingKeys: String, CodingKey {
      case index, delta
      case finishReason = "finish_reason"
    }
  }

  struct Usage: Decodable {
    let promptTokens: Int
    let completionTokens: Int

    enum CodingKeys: String, CodingKey {
      case promptTokens = "prompt_tokens"
      case completionTokens = "completion_tokens"
    }
  }

  let choices: [Choice]?
  let usage: Usage?
  let error: ServerErrorPayload?
}

private struct ResponseEvent: Decodable {
  struct Response: Decodable {
    struct Usage: Decodable {
      let inputTokens: Int
      let outputTokens: Int

      enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
      }
    }

    struct IncompleteDetails: Decodable { let reason: String }

    let usage: Usage?
    let error: ServerErrorPayload?
    let incompleteDetails: IncompleteDetails?

    enum CodingKeys: String, CodingKey {
      case usage, error
      case incompleteDetails = "incomplete_details"
    }
  }

  let type: String?
  let delta: String?
  let response: Response?
  let error: ServerErrorPayload?
  let publicCode: String?

  private enum CodingKeys: String, CodingKey { case type, delta, response, error }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    type = try container.decodeIfPresent(String.self, forKey: .type)
    delta = try container.decodeIfPresent(String.self, forKey: .delta)
    response = try container.decodeIfPresent(Response.self, forKey: .response)
    error = try container.decodeIfPresent(ServerErrorPayload.self, forKey: .error)
    publicCode = try ServerErrorPayload(from: decoder).publicCode
  }
}
