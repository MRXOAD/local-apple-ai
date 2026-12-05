import CoreKit
import Foundation
import Testing

@testable import CompanionSyncKit

struct WatchRelayWireTests {
  @Test func fitsEncodedBudgetBeforeRemovingEvents() throws {
    let first = InferenceStreamEvent.token(String(repeating: "\\\r", count: 7_000))
    let second = InferenceStreamEvent.reasoning(String(repeating: "中", count: 4_000))
    var queue = WatchRelayEventQueue()
    try queue.append(first)
    try queue.append(second)

    let batch = try queue.takeBatch(done: true)
    #expect(batch == .batch([first], done: false))
    #expect(try WatchRelayEventQueue.encode(batch).count <= WatchRelayEventQueue.messageLimit)
    #expect(try queue.takeBatch(done: true) == .batch([second], done: true))
    #expect(queue.isEmpty)
  }

  @Test func oversizedTextAndReasoningSplitWithoutLosingUnicode() throws {
    let original = String(repeating: "一👩🏽‍💻\\\n", count: 2_000)
    var queue = WatchRelayEventQueue()
    try queue.append(.reasoning(original))
    try queue.append(.token(original))

    var text = ""
    var reasoning = ""
    var chunkCount = 0
    while !queue.isEmpty {
      let reply = try queue.takeBatch(done: true)
      let data = try WatchRelayEventQueue.encode(reply)
      #expect(data.count <= WatchRelayEventQueue.messageLimit)
      guard
        case .batch(let events, let done) = try JSONDecoder().decode(
          WatchRelayReply.self, from: data)
      else { throw InferenceError.invalidResponse("Expected a batch.") }
      try #require(!events.isEmpty)
      #expect(done == queue.isEmpty)
      for event in events {
        chunkCount += 1
        switch event {
        case .token(let delta): text += delta
        case .reasoning(let delta): reasoning += delta
        default: Issue.record("Unexpected relay event")
        }
      }
    }
    #expect(chunkCount > 2)
    #expect(text.utf8.elementsEqual(original.utf8))
    #expect(reasoning.utf8.elementsEqual(original.utf8))
  }

  @Test func boundedBacklogFailsExplicitlyAndRetainsQueuedEvents() throws {
    var queue = WatchRelayEventQueue()
    let event = InferenceStreamEvent.token(String(repeating: "a", count: 30_000))
    for _ in 0..<4 { try queue.append(event) }
    #expect(
      throws: InferenceError.invalidResponse(
        "The iPhone relay output exceeded its queue capacity. Try a shorter reply.")
    ) {
      try queue.append(event)
    }
    for index in 0..<4 {
      #expect(try queue.takeBatch(done: true) == .batch([event], done: index == 3))
    }
  }

  @Test func missingRPCReplyTimesOut() async {
    let rpc = WatchRelayRPC(deadline: .now + .milliseconds(25))
    await #expect(throws: InferenceError.invalidResponse("The iPhone relay timed out.")) {
      try await rpc.value()
    }
    rpc.replyHandler(Data([1]))
  }

  @Test func lateRPCReplyCannotWinBeforeTimeoutTaskIsScheduled() async {
    let rpc = WatchRelayRPC(deadline: .now - .milliseconds(1))
    rpc.replyHandler(Data([1]))
    await #expect(throws: InferenceError.invalidResponse("The iPhone relay timed out.")) {
      try await rpc.value()
    }
  }

  @Test func rpcCompletesOnReplyAndHonorsTaskCancellation() async throws {
    let rpc = WatchRelayRPC(deadline: .now + .seconds(3))
    let body = Data([1])
    await Task.detached { rpc.replyHandler(body) }.value
    #expect(try await rpc.value() == body)

    let cancelled = WatchRelayRPC(deadline: .now + .seconds(3))
    let task = Task { try await cancelled.value() }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    cancelled.replyHandler(body)
  }
}
