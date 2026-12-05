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
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 60
    configuration.timeoutIntervalForResource = 600
    self.session = session ?? URLSession(configuration: configuration)
  }

  public func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
    let (headers, headerContinuation) = AsyncThrowingStream<URLResponse, Error>.makeStream()
    let (body, bodyContinuation) = AsyncThrowingStream<Data, Error>.makeStream(
      bufferingPolicy: .bufferingOldest(64))
    let task = session.dataTask(with: request)
    task.delegate = StreamDelegate(headers: headerContinuation, body: bodyContinuation)
    bodyContinuation.onTermination = { @Sendable [weak task] _ in task?.cancel() }
    do {
      let response = try await withTaskCancellationHandler {
        try Task.checkCancellation()
        task.resume()
        var iterator = headers.makeAsyncIterator()
        let response = try await iterator.next()
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
          throw InferenceError.invalidResponse("The endpoint did not return an HTTP response.")
        }
        return http
      } onCancel: {
        task.cancel()
      }
      return HTTPStreamResponse(
        statusCode: response.statusCode,
        contentType: response.value(forHTTPHeaderField: "Content-Type"),
        body: body, cancel: { task.cancel() })
    } catch {
      task.cancel()
      throw error
    }
  }

  private final class StreamDelegate: NSObject, URLSessionDataDelegate {
    let headers: AsyncThrowingStream<URLResponse, Error>.Continuation
    let body: AsyncThrowingStream<Data, Error>.Continuation

    init(
      headers: AsyncThrowingStream<URLResponse, Error>.Continuation,
      body: AsyncThrowingStream<Data, Error>.Continuation
    ) {
      self.headers = headers
      self.body = body
    }

    func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }

    func urlSession(
      _ session: URLSession,
      dataTask: URLSessionDataTask,
      didReceive response: URLResponse,
      completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
      headers.yield(response)
      headers.finish()
      completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      let chunkSize = 16_384
      for offset in stride(from: 0, to: data.count, by: chunkSize) {
        let index = data.startIndex + offset
        let chunk = data.subdata(in: index..<min(index + chunkSize, data.endIndex))
        switch body.yield(chunk) {
        case .enqueued: continue
        case .dropped:
          body.finish(
            throwing: InferenceError.invalidResponse("The HTTP stream exceeded its buffer limit."))
          return
        case .terminated: return
        @unknown default: return
        }
      }
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
      headers.finish(throwing: error)
      body.finish(throwing: error)
    }
  }
}
