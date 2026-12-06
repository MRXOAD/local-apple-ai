import CloudProviderKit
import CoreKit
import Foundation
import Testing

struct SSETests {
  @Test func parserPreservesFramingAcrossCRLFAndSplitUTF8() throws {
    let source = "\u{FEFF}: heartbeat\r\nevent: message\r\ndata: 一\r\ndata: 二\r\n\r\ndata: final"
    var parser = SSELineParser()
    var events: [ServerSentEvent] = []
    for byte in source.utf8 { events += try parser.consume(Data([byte])) }
    #expect(events == [ServerSentEvent(name: "message", data: "一\n二")])
    #expect(try parser.finish() == ServerSentEvent(data: "final"))
  }

  @Test func responsesIncompletePreservesUsageAndReason() throws {
    var decoder = OpenAIStreamEventDecoder(style: .responses)
    let event = ServerSentEvent(
      data: """
        {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":6,"output_tokens":3}}}
        """)
    #expect(
      try decoder.decode(event) == [
        .usage(.init(inputTokens: 6, outputTokens: 3)), .finished(.length),
      ])
    #expect(try decoder.finish().isEmpty)
  }

  @Test(arguments: [
    "response.output_text.delta", "response.refusal.delta",
    "response.reasoning_text.delta", "response.reasoning_summary_text.delta",
  ])
  func responsesIgnoresEmptyDeltas(_ type: String) throws {
    var decoder = OpenAIStreamEventDecoder(style: .responses)
    let event = ServerSentEvent(data: #"{"type":"\#(type)","delta":""}"#)
    #expect(try decoder.decode(event).isEmpty)
    #expect(!decoder.isFinished)
  }

  @Test func responsesExplicitlyFailsOnProviderError() throws {
    var decoder = OpenAIStreamEventDecoder(style: .responses)
    let event = ServerSentEvent(
      data: """
        {"type":"response.failed","response":{"error":{"code":"model_not_found","param":null,"status":404,"details":{"id":1}}}}
        """)
    #expect(throws: InferenceError.serverError(code: "model_not_found")) {
      try decoder.decode(event)
    }
  }

  @Test func responsesDecodesTopLevelErrorCode() throws {
    var decoder = OpenAIStreamEventDecoder(style: .responses)
    let event = ServerSentEvent(
      data: #"{"type":"error","code":"rate_limit_exceeded","param":null,"sequence_number":1}"#)
    #expect(throws: InferenceError.serverError(code: "rate_limit_exceeded")) {
      try decoder.decode(event)
    }
  }

  @Test func truncatedAndMalformedStreamsAreErrors() throws {
    var decoder = OpenAIStreamEventDecoder(style: .responses)
    #expect(
      throws: InferenceError.invalidResponse("The endpoint sent a malformed inference event.")
    ) {
      try decoder.decode(ServerSentEvent(data: "not JSON"))
    }
    #expect(
      throws: InferenceError.invalidResponse(
        "The inference stream closed before a completion event.")
    ) {
      try decoder.finish()
    }
  }

  @Test func chatFinishReasonCanTerminateOnCleanEOF() throws {
    var decoder = OpenAIStreamEventDecoder(style: .chatCompletions)
    let event = ServerSentEvent(
      data: """
        {"choices":[{"delta":{},"finish_reason":"content_filter"}]}
        """)
    #expect(try decoder.decode(event).isEmpty)
    #expect(try decoder.finish() == [.finished(.contentFilter)])
  }
}
