import CloudProviderKit
import CoreKit
import Foundation
import Testing

struct OpenAICompatibleProviderTests {
  private let request = InferenceRequest(
    messages: [.init(role: .system, content: "Be brief."), .init(role: .user, content: "Hello")],
    maxOutputTokens: 80
  )

  @Test func responsesRequestUsesKeychainContractAndStreamEvents() async throws {
    let transport = StubTransport(
      body: """
        event: response.created
        data: {"type":"response.created"}

        data: {"type":"response.reasoning_summary_text.delta","delta":"Thinking"}

        data: {"type":"response.output_text.delta","delta":"Hello"}

        data: {"type":"response.completed","response":{"usage":{"input_tokens":12,"output_tokens":5}}}

        """)
    let provider = try makeProvider(transport, style: .responses, secret: "test-token")
    let events = try await collect(provider.stream(request))
    #expect(
      events == [
        .reasoning("Thinking"), .token("Hello"), .usage(.init(inputTokens: 12, outputTokens: 5)),
        .finished(.stop),
      ])

    let sent = try #require(await transport.lastRequest)
    #expect(sent.url?.absoluteString == "https://provider.example/api/v1/responses")
    #expect(sent.httpMethod == "POST")
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
    #expect(sent.value(forHTTPHeaderField: "Accept") == "text/event-stream")
    #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let body = try bodyDictionary(sent)
    #expect(body["model"] as? String == "configured-model")
    #expect(body["stream"] as? Bool == true)
    #expect(body["store"] as? Bool == false)
    #expect(body["max_output_tokens"] as? Int == 80)
    #expect((body["input"] as? [[String: String]])?.map { $0["role"] } == ["system", "user"])
  }

  @Test func lanChatCompletionsSupportsReasoningAndUsageWithoutAKey() async throws {
    let transport = StubTransport(
      body: """
        data: {"choices":[{"index":0,"delta":{"reasoning_content":"Check"},"finish_reason":null}]}

        data: {"choices":[{"index":0,"delta":{"content":"Yes"},"finish_reason":"length"}]}

        data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":3}}

        data: [DONE]

        """)
    let provider = try makeProvider(transport, style: .chatCompletions, tier: .lan)
    let events = try await collect(provider.stream(request))
    #expect(
      events == [
        .reasoning("Check"), .token("Yes"), .usage(.init(inputTokens: 10, outputTokens: 3)),
        .finished(.length),
      ])

    let sent = try #require(await transport.lastRequest)
    #expect(sent.url?.absoluteString == "http://studio.local:11434/v1/chat/completions")
    #expect(sent.value(forHTTPHeaderField: "Authorization") == nil)
    let body = try bodyDictionary(sent)
    #expect(body["max_tokens"] as? Int == 80)
    #expect(body["max_completion_tokens"] == nil)
    #expect(body["stream_options"] == nil)
    #expect(
      (body["messages"] as? [[String: String]])?.last == ["role": "user", "content": "Hello"])
  }

  @Test func cloudChatRequestsUsageAndUsesCompletionLimit() async throws {
    let transport = StubTransport(body: "data: [DONE]\n\n")
    let provider = try makeProvider(transport, style: .chatCompletions, secret: "test-token")
    #expect(try await collect(provider.stream(request)) == [.finished(.stop)])
    let sent = try #require(await transport.lastRequest)
    let body = try bodyDictionary(sent)
    #expect(body["max_completion_tokens"] as? Int == 80)
    #expect((body["stream_options"] as? [String: Bool])?["include_usage"] == true)
  }

  @Test(arguments: [301, 401, 429, 503])
  func httpFailuresRemainExplicit(_ status: Int) async throws {
    let transport = StubTransport(statusCode: status, contentType: "application/json", body: "{}")
    let provider = try makeProvider(transport, style: .responses)
    await #expect(throws: InferenceError.httpError(statusCode: status)) {
      try await collect(provider.stream(request))
    }
  }

  @Test func missingCredentialPreventsARequest() async throws {
    let transport = StubTransport(body: "")
    let provider = try makeProvider(transport, style: .responses, requireKey: true)
    let expected = "Save the API key in Keychain first."
    let device = DeviceCapability(platform: .macOS, physicalMemoryBytes: 0)
    #expect(await provider.availability(for: device) == .unavailable(reason: expected))
    await #expect(throws: InferenceError.providerUnavailable(id: "test", reason: expected)) {
      try await collect(provider.stream(request))
    }
    #expect(await transport.lastRequest == nil)
  }

  @Test func badContentTypeFailsBeforeParsing() async throws {
    let provider = try makeProvider(
      StubTransport(contentType: "application/json", body: "{}"), style: .responses)
    await #expect(
      throws: InferenceError.invalidResponse("The inference endpoint did not return an SSE stream.")
    ) {
      try await collect(provider.stream(request))
    }
  }

  @Test func cloudRejectsPlainHTTP() throws {
    let url = try #require(URL(string: "http://provider.example/v1"))
    #expect(throws: InferenceError.self) {
      try OpenAICompatibleProvider(
        id: "test", displayName: "Test", tier: .cloud, baseURL: url, modelID: "model",
        style: .responses, secretStore: InMemorySecretStore(), transport: StubTransport(body: "")
      )
    }
  }

  private func makeProvider(
    _ transport: StubTransport, style: OpenAIAPIStyle, tier: InferenceTier = .cloud,
    secret: String? = nil, requireKey: Bool = false
  ) throws -> OpenAICompatibleProvider {
    let endpoint = tier == .cloud ? "https://provider.example/api/v1/" : "http://studio.local:11434"
    let store = InMemorySecretStore(secrets: secret.map { ["account": $0] } ?? [:])
    return try OpenAICompatibleProvider(
      id: "test", displayName: "Test", tier: tier, baseURL: #require(URL(string: endpoint)),
      modelID: "configured-model", style: style,
      secretAccount: (requireKey || secret != nil) ? "account" : nil,
      secretStore: store, transport: transport
    )
  }

  private func bodyDictionary(_ sent: URLRequest) throws -> [String: Any] {
    let data = try #require(sent.httpBody)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private func collect(_ stream: InferenceStream) async throws -> [InferenceStreamEvent] {
    var events: [InferenceStreamEvent] = []
    for try await event in stream { events.append(event) }
    return events
  }
}

private actor StubTransport: HTTPStreamTransport {
  let statusCode: Int
  let contentType: String
  let body: String
  private(set) var lastRequest: URLRequest?

  init(
    statusCode: Int = 200, contentType: String = "text/event-stream; charset=utf-8", body: String
  ) {
    self.statusCode = statusCode
    self.contentType = contentType
    self.body = body
  }

  func stream(for request: URLRequest) -> HTTPStreamResponse {
    lastRequest = request
    let chunks = AsyncThrowingStream<Data, Error> { continuation in
      for byte in body.utf8 { continuation.yield(Data([byte])) }
      continuation.finish()
    }
    return HTTPStreamResponse(statusCode: statusCode, contentType: contentType, body: chunks)
  }
}
