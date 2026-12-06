import CoreKit
import Foundation

public enum OpenAIAPIStyle: String, CaseIterable, Codable, Identifiable, Sendable {
  case responses, chatCompletions

  public var id: Self { self }
  public var displayName: String { self == .responses ? "Responses" : "Chat Completions" }
}

public struct OpenAICompatibleProvider: LLMProvider {
  public let id: String
  public let displayName: String
  public let tier: InferenceTier
  public let supportedPlatforms: Set<ApplePlatform>
  public var lanEndpoint: URL? { tier == .lan ? endpoint : nil }

  private let endpoint: URL
  private let modelID: String
  private let style: OpenAIAPIStyle
  private let secretAccount: String?
  private let secretStore: any SecretStore
  private let transport: any HTTPStreamTransport

  /// When `secretAccount` is present, a nonempty credential is required for both availability and inference.
  public init(
    id: String,
    displayName: String,
    tier: InferenceTier,
    baseURL: URL,
    modelID: String,
    style: OpenAIAPIStyle,
    secretAccount: String? = nil,
    secretStore: any SecretStore,
    transport: any HTTPStreamTransport = URLSessionStreamTransport(),
    supportedPlatforms: Set<ApplePlatform> = Set(ApplePlatform.allCases)
  ) throws {
    guard tier == .cloud || tier == .lan else {
      throw InferenceError.invalidRequest("An HTTP provider must use the LAN or cloud tier.")
    }
    endpoint = try Self.endpoint(for: baseURL, tier: tier, style: style)
    let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedModel.isEmpty else {
      throw InferenceError.invalidRequest("Enter an endpoint model ID.")
    }
    self.id = id
    self.displayName = displayName
    self.tier = tier
    self.supportedPlatforms = supportedPlatforms
    self.modelID = trimmedModel
    self.style = style
    self.secretAccount = secretAccount
    self.secretStore = secretStore
    self.transport = transport
  }

  public func availability(for capability: DeviceCapability) async -> ProviderAvailability {
    guard supportedPlatforms.contains(capability.platform) else {
      return .unavailable(reason: "Unsupported on \(capability.platform.rawValue).")
    }
    do {
      _ = try await bearerToken()
      return .available
    } catch let InferenceError.providerUnavailable(_, reason) {
      return .unavailable(reason: reason)
    } catch {
      return .unavailable(reason: error.localizedDescription)
    }
  }

  public func stream(_ request: InferenceRequest) -> InferenceStream {
    makeInferenceStream { continuation in
      let response = try await transport.stream(for: makeRequest(request))
      defer { response.cancel() }
      guard (200..<300).contains(response.statusCode) else {
        throw InferenceError.httpError(statusCode: response.statusCode)
      }
      if let contentType = response.contentType?.split(separator: ";").first,
        contentType.trimmingCharacters(in: .whitespaces).lowercased() != "text/event-stream"
      {
        throw InferenceError.invalidResponse("The inference endpoint did not return an SSE stream.")
      }

      var parser = SSELineParser()
      var decoder = OpenAIStreamEventDecoder(style: style)
      for try await chunk in response.body {
        try Task.checkCancellation()
        for event in try parser.consume(chunk) {
          for value in try decoder.decode(event) { continuation.yield(value) }
          if decoder.isFinished { return }
        }
      }
      if let event = try parser.finish() {
        for value in try decoder.decode(event) { continuation.yield(value) }
      }
      for value in try decoder.finish() { continuation.yield(value) }
    }
  }

  private func makeRequest(_ request: InferenceRequest) async throws -> URLRequest {
    try request.validate()
    var http = URLRequest(url: endpoint)
    http.httpMethod = "POST"
    http.setValue("application/json", forHTTPHeaderField: "Content-Type")
    http.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    if let token = try await bearerToken() {
      http.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    let messages = request.messages.map { WireMessage(role: $0.role, content: $0.content) }
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    switch style {
    case .responses:
      http.httpBody = try encoder.encode(
        ResponsesRequest(model: modelID, input: messages, maxOutputTokens: request.maxOutputTokens)
      )
    case .chatCompletions:
      http.httpBody = try encoder.encode(
        ChatRequest(
          model: modelID, messages: messages,
          maxTokens: tier == .lan ? request.maxOutputTokens : nil,
          maxCompletionTokens: tier == .cloud ? request.maxOutputTokens : nil,
          streamOptions: tier == .cloud ? ChatRequest.StreamOptions() : nil
        )
      )
    }
    return http
  }

  private func bearerToken() async throws -> String? {
    guard let secretAccount else { return nil }
    guard let secret = try await secretStore.secret(for: secretAccount), !secret.isEmpty else {
      throw InferenceError.providerUnavailable(
        id: id, reason: "Save the API key in Keychain first.")
    }
    guard secret.utf8.allSatisfy({ (33...126).contains($0) }) else {
      throw InferenceError.invalidRequest("The API key contains invalid characters.")
    }
    return secret
  }

  private static func endpoint(for url: URL, tier: InferenceTier, style: OpenAIAPIStyle) throws
    -> URL
  {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let host = parts.host, !host.isEmpty, let scheme = parts.scheme?.lowercased(),
      scheme == "https" || (scheme == "http" && tier == .lan),
      parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
      parts.port.map({ (1...65_535).contains($0) }) ?? true
    else {
      throw InferenceError.invalidRequest(
        "Enter a base URL without credentials or a query. Cloud endpoints require HTTPS.")
    }
    guard tier != .lan || LocalNetworkAddress.isLANEndpoint(url) else {
      throw InferenceError.invalidRequest(
        "A LAN provider requires a local or private-network endpoint.")
    }
    let path = parts.path.split(separator: "/")
    guard !path.contains(".."), !parts.path.contains("\\") else {
      throw InferenceError.invalidRequest("The base URL cannot contain parent-directory segments.")
    }
    guard path.suffix(2) != ["chat", "completions"], path.last != "responses" else {
      throw InferenceError.invalidRequest(
        "Enter the base URL through /v1, without the inference endpoint path.")
    }
    let api = path.contains(where: Self.isVersionSegment) ? url : url.appendingPathComponent("v1")
    switch style {
    case .responses: return api.appendingPathComponent("responses")
    case .chatCompletions:
      return api.appendingPathComponent("chat").appendingPathComponent("completions")
    }
  }

  private static func isVersionSegment(_ segment: Substring) -> Bool {
    let bytes = segment.utf8
    guard bytes.first == 118 || bytes.first == 86,
      let first = bytes.dropFirst().first, (48...57).contains(first)
    else {
      return false
    }
    return bytes.dropFirst().allSatisfy { byte in
      (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        || byte == 45 || byte == 46 || byte == 95
    }
  }

  private struct WireMessage: Encodable {
    let role: ChatMessage.Role
    let content: String
  }

  private struct ResponsesRequest: Encodable {
    let model: String
    let input: [WireMessage]
    let maxOutputTokens: Int?
    let stream = true
    let store = false
  }

  private struct ChatRequest: Encodable {
    struct StreamOptions: Encodable { let includeUsage = true }

    let model: String
    let messages: [WireMessage]
    let maxTokens: Int?
    let maxCompletionTokens: Int?
    let streamOptions: StreamOptions?
    let stream = true
  }
}
