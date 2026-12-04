import CoreKit
import Foundation

public struct HTTPStreamResponse: Sendable {
  public let statusCode: Int
  public let contentType: String?
  public let body: AsyncThrowingStream<Data, Error>
  public let cancel: @Sendable () -> Void

  public init(
    statusCode: Int,
    contentType: String? = nil,
    body: AsyncThrowingStream<Data, Error>,
    cancel: @escaping @Sendable () -> Void = {}
  ) {
    self.statusCode = statusCode
    self.contentType = contentType
    self.body = body
    self.cancel = cancel
  }
}

public protocol HTTPStreamTransport: Sendable {
  func stream(for request: URLRequest) async throws -> HTTPStreamResponse
}

public struct URLSessionStreamTransport: HTTPStreamTransport {
  private let session: URLSession

  public init(session: URLSession? = nil) {
    self.session = session ?? URLSession(configuration: .ephemeral)
  }

  public func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
    let (bytes, response) = try await session.bytes(for: request, delegate: RejectRedirects())
    let task = bytes.task
    guard let http = response as? HTTPURLResponse else {
      task.cancel()
      throw InferenceError.invalidResponse("The endpoint did not return an HTTP response.")
    }
    let chunks = URLSessionChunks(bytes: bytes.makeAsyncIterator())
    return HTTPStreamResponse(
      statusCode: http.statusCode,
      contentType: http.value(forHTTPHeaderField: "Content-Type"),
      body: AsyncThrowingStream(unfolding: { try await chunks.next() }),
      cancel: { task.cancel() }
    )
  }

  private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }
}

private actor URLSessionChunks {
  private var bytes: URLSession.AsyncBytes.Iterator?

  init(bytes: URLSession.AsyncBytes.Iterator) { self.bytes = bytes }

  func next() async throws -> Data? {
    guard var iterator = bytes else {
      throw InferenceError.invalidResponse("An HTTP stream supports a single reader.")
    }
    bytes = nil
    defer { bytes = iterator }
    var chunk = Data()
    while let byte = try await iterator.next() {
      chunk.append(byte)
      // Preserve blank lines and bound the work before handing data to the SSE parser.
      if byte == 10 || byte == 13 || chunk.count == 4_096 { break }
    }
    return chunk.isEmpty ? nil : chunk
  }
}
