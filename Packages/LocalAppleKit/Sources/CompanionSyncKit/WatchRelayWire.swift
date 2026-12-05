import CoreKit
import Foundation

enum WatchRelayReply: Codable, Equatable, Sendable {
  case ready
  case batch([InferenceStreamEvent], done: Bool)
  case failure(String)
}

struct WatchRelayEventQueue {
  static let messageLimit = 32_768
  private static let backlogLimit = 4 * messageLimit

  private struct Entry {
    let event: InferenceStreamEvent
    let bytes: Int
  }

  private var entries: [Entry] = []
  private var queuedBytes = 0
  var isEmpty: Bool { entries.isEmpty }

  mutating func append(_ event: InferenceStreamEvent) throws {
    let bytes = try Self.encode(.batch([event], done: false)).count
    if bytes <= Self.messageLimit {
      guard bytes <= Self.backlogLimit - queuedBytes else {
        throw InferenceError.invalidResponse(
          "The iPhone relay output exceeded its queue capacity. Try a shorter reply.")
      }
      entries.append(Entry(event: event, bytes: bytes))
      queuedBytes += bytes
      return
    }

    switch event {
    case .token(let text):
      try appendSplit(text, event: InferenceStreamEvent.token)
    case .reasoning(let text):
      try appendSplit(text, event: InferenceStreamEvent.reasoning)
    case .usage, .finished:
      throw InferenceError.invalidResponse("An iPhone relay event exceeded its size limit.")
    }
  }

  mutating func takeBatch(done: Bool) throws -> WatchRelayReply {
    var events: [InferenceStreamEvent] = []
    var removedBytes = 0
    for entry in entries.prefix(32) {
      let candidate = events + [entry.event]
      guard try Self.encode(.batch(candidate, done: false)).count <= Self.messageLimit else {
        break
      }
      events = candidate
      removedBytes += entry.bytes
    }
    entries.removeFirst(events.count)
    queuedBytes -= removedBytes
    return .batch(events, done: done && isEmpty)
  }

  private mutating func appendSplit(
    _ text: String, event: (String) -> InferenceStreamEvent
  ) throws {
    let scalars = text.unicodeScalars
    let middle = scalars.index(scalars.startIndex, offsetBy: scalars.count / 2)
    guard middle != scalars.startIndex else {
      throw InferenceError.invalidResponse("An iPhone relay event could not be split.")
    }
    try append(event(String(scalars[..<middle])))
    try append(event(String(scalars[middle...])))
  }

  static func encode(_ reply: WatchRelayReply) throws -> Data { try JSONEncoder().encode(reply) }
}

struct WatchRelayRPC: Sendable {
  private static let timeoutError = InferenceError.invalidResponse("The iPhone relay timed out.")
  private let replies: AsyncThrowingStream<Data, Error>
  private let continuation: AsyncThrowingStream<Data, Error>.Continuation
  private let deadline: ContinuousClock.Instant

  init(deadline: ContinuousClock.Instant) {
    (replies, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(1))
    self.deadline = deadline
  }

  var replyHandler: @Sendable (Data) -> Void {
    { [continuation, deadline] reply in
      guard ContinuousClock.now < deadline else {
        continuation.finish(throwing: Self.timeoutError)
        return
      }
      continuation.yield(reply)
      continuation.finish()
    }
  }

  var errorHandler: @Sendable (any Error) -> Void {
    { [continuation, deadline] error in
      continuation.finish(throwing: ContinuousClock.now < deadline ? error : Self.timeoutError)
    }
  }

  func value() async throws -> Data {
    let timeout = Task { [continuation, deadline] in
      do {
        try await ContinuousClock().sleep(until: deadline)
        continuation.finish(throwing: Self.timeoutError)
      } catch {
        return
      }
    }
    defer {
      timeout.cancel()
      continuation.finish()
    }
    try Task.checkCancellation()
    var iterator = replies.makeAsyncIterator()
    let reply = try await iterator.next()
    try Task.checkCancellation()
    guard let reply else {
      throw InferenceError.invalidResponse("The iPhone relay sent no reply.")
    }
    return reply
  }
}
