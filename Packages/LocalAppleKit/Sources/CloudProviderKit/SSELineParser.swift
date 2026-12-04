import CoreKit
import Foundation

public struct ServerSentEvent: Equatable, Sendable {
  public let name: String?
  public let data: String

  public init(name: String? = nil, data: String) {
    self.name = name
    self.data = data
  }
}

public struct SSELineParser: Sendable {
  private static let eventLimit = 1_048_576
  private var line: [UInt8] = []
  private var skipLineFeed = false
  private var firstLine = true
  private var dataLines: [String] = []
  private var eventBytes = 0
  private var name: String?

  public init() {}

  public mutating func consume(_ chunk: Data) throws -> [ServerSentEvent] {
    var events: [ServerSentEvent] = []
    for byte in chunk {
      if skipLineFeed {
        skipLineFeed = false
        if byte == 10 { continue }
      }
      if byte == 10 || byte == 13 {
        if let event = try consumeLine() { events.append(event) }
        skipLineFeed = byte == 13
      } else {
        guard line.count < Self.eventLimit else { throw Self.oversizedEvent }
        line.append(byte)
      }
    }
    return events
  }

  public mutating func finish() throws -> ServerSentEvent? {
    if !line.isEmpty { _ = try consumeLine() }
    return dispatchEvent()
  }

  private mutating func consumeLine() throws -> ServerSentEvent? {
    guard var text = String(bytes: line, encoding: .utf8) else {
      throw InferenceError.invalidResponse("The SSE stream contains invalid UTF-8.")
    }
    line.removeAll(keepingCapacity: true)
    if firstLine {
      firstLine = false
      if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
    }
    if text.isEmpty { return dispatchEvent() }
    if text.hasPrefix(":") { return nil }

    let colon = text.firstIndex(of: ":") ?? text.endIndex
    let field = text[..<colon]
    let start = colon == text.endIndex ? colon : text.index(after: colon)
    let value = text[start...].hasPrefix(" ") ? text[start...].dropFirst() : text[start...]

    switch field {
    case "event": name = String(value)
    case "data":
      eventBytes += value.utf8.count + 1
      guard eventBytes <= Self.eventLimit else { throw Self.oversizedEvent }
      dataLines.append(String(value))
    default: break
    }
    return nil
  }

  private mutating func dispatchEvent() -> ServerSentEvent? {
    defer {
      dataLines.removeAll(keepingCapacity: true)
      eventBytes = 0
      name = nil
    }
    guard !dataLines.isEmpty else { return nil }
    return ServerSentEvent(name: name, data: dataLines.joined(separator: "\n"))
  }

  private static var oversizedEvent: InferenceError {
    .invalidResponse("The SSE stream exceeded the maximum event size.")
  }
}
