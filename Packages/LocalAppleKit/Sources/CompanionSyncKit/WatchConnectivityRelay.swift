#if canImport(WatchConnectivity) && (os(iOS) || os(watchOS))
  import CoreKit
  import Foundation
  import WatchConnectivity

  #if os(iOS)
    import UIKit
  #endif

  @MainActor
  public final class WatchConnectivityRelay: NSObject, CompanionRelayTransport, WCSessionDelegate {
    private enum Command: Codable, Sendable {
      case probe
      case start(UUID, InferenceRequest)
      case poll(UUID)
      case cancel(UUID)
    }

    private static let responseTokenLimit = 256
    private let session: WCSession?
    private var activationError: String?

    #if os(iOS)
      private struct Job {
        let id: UUID
        var events = WatchRelayEventQueue()
        var failure: String?
        var done = false
      }

      private let handleRequest: (@Sendable (InferenceRequest) -> InferenceStream)?
      private let checkPhone: (@Sendable () async -> ProviderAvailability)?
      private var job: Job?
      private var producer: Task<Void, Never>?
      private var expiry: Task<Void, Never>?
      private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    public init(
      checkPhone: (@Sendable () async -> ProviderAvailability)? = nil,
      handleRequest: (@Sendable (InferenceRequest) -> InferenceStream)? = nil
    ) {
      session = WCSession.isSupported() ? .default : nil
      #if os(iOS)
        self.checkPhone = checkPhone
        self.handleRequest = handleRequest
      #endif
      super.init()
      session?.delegate = self
      session?.activate()
    }

    public func availability() async -> ProviderAvailability {
      guard let session else { return .unavailable(reason: "Watch Connectivity is unavailable.") }
      if let activationError { return .unavailable(reason: activationError) }
      guard session.activationState == .activated, session.isReachable else {
        return .unavailable(
          reason: "The paired device is not reachable through Watch Connectivity.")
      }
      #if os(watchOS)
        do {
          switch try await exchange(.probe, deadline: ContinuousClock.now + .seconds(5)) {
          case .ready: return .available
          case .failure(let reason): return .unavailable(reason: reason)
          case .batch:
            return .unavailable(reason: "The iPhone relay sent an unexpected probe result.")
          }
        } catch {
          return .unavailable(reason: error.localizedDescription)
        }
      #else
        return .available
      #endif
    }

    public nonisolated func stream(_ request: InferenceRequest) -> InferenceStream {
      makeInferenceStream { continuation in
        #if os(watchOS)
          try await self.requestStream(request, into: continuation)
        #else
          throw InferenceError.providerUnavailable(
            id: "companion-iphone", reason: "Start the relay on Apple Watch.")
        #endif
      }
    }

    public nonisolated func session(
      _ session: WCSession,
      activationDidCompleteWith activationState: WCSessionActivationState,
      error: (any Error)?
    ) {
      let message = error?.localizedDescription
      Task { @MainActor in activationError = message }
    }

    #if os(watchOS)
      private func requestStream(
        _ request: InferenceRequest, into continuation: InferenceStream.Continuation
      ) async throws {
        try request.validate()
        let id = UUID()
        var complete = false
        defer {
          // A disconnected watch may be unable to cancel. The phone also expires the job.
          if !complete, let session, session.activationState == .activated, session.isReachable,
            let data = try? JSONEncoder().encode(Command.cancel(id))
          {
            session.sendMessageData(data, replyHandler: nil, errorHandler: nil)
          }
        }

        let relayRequest = InferenceRequest(
          messages: request.messages.map { ChatMessage(role: $0.role, content: $0.content) },
          preferredLocalModelID: request.preferredLocalModelID,
          contextLength: request.contextLength,
          maxOutputTokens: min(
            request.maxOutputTokens ?? Self.responseTokenLimit, Self.responseTokenLimit)
        )
        let deadline = ContinuousClock.now + .seconds(40)
        var command = Command.start(id, relayRequest)
        while !complete {
          try Task.checkCancellation()
          guard ContinuousClock.now < deadline else {
            throw InferenceError.invalidResponse("The iPhone relay timed out.")
          }
          switch try await exchange(command, deadline: min(deadline, .now + .seconds(5))) {
          case .ready:
            throw InferenceError.invalidResponse("The iPhone relay sent an unexpected response.")
          case .failure(let message):
            throw InferenceError.providerUnavailable(id: "companion-iphone", reason: message)
          case .batch(let events, let done):
            for event in events { continuation.yield(event) }
            complete = done
          }
          if !complete {
            command = .poll(id)
            try await Task.sleep(for: .milliseconds(250))
          }
        }
      }

      private func exchange(_ command: Command, deadline: ContinuousClock.Instant) async throws
        -> WatchRelayReply
      {
        try Task.checkCancellation()
        guard let session, session.activationState == .activated, session.isReachable else {
          throw InferenceError.providerUnavailable(
            id: "companion-iphone", reason: "The iPhone became unreachable.")
        }
        let data = try JSONEncoder().encode(command)
        guard data.count <= WatchRelayEventQueue.messageLimit else {
          throw InferenceError.invalidRequest(
            "This conversation is too large for the Watch relay. Start a new chat.")
        }
        let rpc = WatchRelayRPC(deadline: deadline)
        Self.send(data, over: session, rpc: rpc)
        let reply = try await rpc.value()
        guard reply.count <= WatchRelayEventQueue.messageLimit else {
          throw InferenceError.invalidResponse("The iPhone relay reply exceeded its size limit.")
        }
        return try JSONDecoder().decode(WatchRelayReply.self, from: reply)
      }

      private nonisolated static func send(
        _ data: Data, over session: WCSession, rpc: WatchRelayRPC
      ) {
        session.sendMessageData(
          data, replyHandler: rpc.replyHandler, errorHandler: rpc.errorHandler)
      }
    #endif

    #if os(iOS)
      public nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

      public nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in
          clearJob()
          self.session?.activate()
        }
      }

      // Watch Connectivity permits replying asynchronously. Only this delegate invocation uses the callback.
      private struct ReplyCallback: @unchecked Sendable {
        let send: (Data) -> Void
      }

      public nonisolated func session(_ session: WCSession, didReceiveMessageData data: Data) {
        guard data.count <= 256,
          case .cancel(let id) = try? JSONDecoder().decode(Command.self, from: data)
        else { return }
        Task { @MainActor in if job?.id == id { clearJob() } }
      }

      public nonisolated func session(
        _ session: WCSession,
        didReceiveMessageData data: Data,
        replyHandler: @escaping (Data) -> Void
      ) {
        let callback = ReplyCallback(send: replyHandler)
        Task { @MainActor in
          do {
            guard data.count <= WatchRelayEventQueue.messageLimit else {
              throw InferenceError.invalidRequest(
                "The Watch relay request exceeded its size limit.")
            }
            let reply = try await handle(JSONDecoder().decode(Command.self, from: data))
            let encoded = try WatchRelayEventQueue.encode(reply)
            guard encoded.count <= WatchRelayEventQueue.messageLimit else {
              clearJob()
              throw InferenceError.invalidResponse(
                "The iPhone relay reply exceeded its size limit.")
            }
            callback.send(encoded)
          } catch {
            let errorReply = WatchRelayReply.failure(
              String(error.localizedDescription.unicodeScalars.prefix(512)))
            // Encoding one bounded Swift string has no fallible values.
            callback.send((try? JSONEncoder().encode(errorReply)) ?? Data())
          }
        }
      }

      private func handle(_ command: Command) async throws -> WatchRelayReply {
        switch command {
        case .probe:
          guard job == nil else { return .failure("The iPhone relay is serving another request.") }
          guard let checkPhone else { return .failure("The iPhone app has no local backend.") }
          switch await checkPhone() {
          case .available: return .ready
          case .unavailable(let reason): return .failure(String(reason.unicodeScalars.prefix(512)))
          }
        case .start(let id, let request):
          guard let handleRequest else { return .failure("The iPhone app has no local backend.") }
          guard job == nil else { return .failure("The iPhone relay is serving another request.") }
          try request.validate()
          guard let maxOutput = request.maxOutputTokens, maxOutput <= Self.responseTokenLimit else {
            return .failure("The Watch relay requires a short output limit.")
          }
          startJob(id: id, request: request, handleRequest: handleRequest)
          return .batch([], done: false)
        case .poll(let id):
          guard let job, job.id == id else { return .failure("The iPhone relay request expired.") }
          // Deliver already generated tokens before surfacing an inference error.
          if job.events.isEmpty, let failure = job.failure {
            clearJob()
            return .failure(failure)
          }
          var queue = job.events
          let reply = try queue.takeBatch(done: job.done && job.failure == nil)
          if case .batch(_, done: true) = reply {
            clearJob()
          } else {
            self.job?.events = queue
          }
          return reply
        case .cancel(let id):
          if job?.id == id { clearJob() }
          return .batch([], done: true)
        }
      }

      private func startJob(
        id: UUID,
        request: InferenceRequest,
        handleRequest: @escaping @Sendable (InferenceRequest) -> InferenceStream
      ) {
        job = Job(id: id)
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Watch inference") {
          [weak self] in
          Task { @MainActor in if self?.job?.id == id { self?.clearJob() } }
        }
        expiry = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(40)) } catch { return }
          if self?.job?.id == id { self?.clearJob() }
        }
        producer = Task { [weak self] in
          do {
            for try await event in handleRequest(request) {
              try Task.checkCancellation()
              guard self?.job?.id == id else { return }
              try self?.job?.events.append(event)
            }
          } catch {
            if self?.job?.id == id {
              self?.job?.failure = String(error.localizedDescription.unicodeScalars.prefix(512))
            }
          }
          if self?.job?.id == id { self?.job?.done = true }
        }
      }

      private func clearJob() {
        job = nil
        producer?.cancel()
        producer = nil
        expiry?.cancel()
        expiry = nil
        if backgroundTask != .invalid {
          let task = backgroundTask
          backgroundTask = .invalid
          UIApplication.shared.endBackgroundTask(task)
        }
      }
    #endif
  }
#endif
