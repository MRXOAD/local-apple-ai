#if canImport(Network) && canImport(dnssd) && !os(watchOS)
  import CoreKit
  import Foundation
  import Network
  import Observation
  import dnssd

  @MainActor
  @Observable
  public final class LANEndpointDiscovery {
    public struct Service: Identifiable, Hashable, Sendable {
      public var id: NWEndpoint { endpoint }
      public let name: String
      public let type: String
      public let domain: String
      fileprivate let endpoint: NWEndpoint
    }

    public static let defaultServiceTypes = ["_ollama._tcp", "_openai._tcp"]
    public private(set) var services: [Service] = []
    public private(set) var issues: [String: String] = [:]

    @ObservationIgnored private let serviceTypes: [String]
    @ObservationIgnored private var browsers: [String: (id: UUID, browser: NWBrowser)] = [:]

    public init(serviceTypes: [String] = defaultServiceTypes) {
      self.serviceTypes = serviceTypes
    }

    public func start() {
      for type in serviceTypes { start(type: type) }
    }

    public func retry(type: String) {
      guard canRetry(type: type) else { return }
      start(type: type)
    }

    public func canRetry(type: String) -> Bool {
      serviceTypes.contains(type) && browsers[type] == nil
    }

    private func start(type: String) {
      guard browsers[type] == nil else { return }
      let id = UUID()
      let browser = NWBrowser(for: .bonjour(type: type, domain: "local."), using: .tcp)
      browser.browseResultsChangedHandler = { @Sendable [weak self] results, _ in
        MainActor.assumeIsolated { self?.setServices(results, type: type, runID: id) }
      }
      browser.stateUpdateHandler = { @Sendable [weak self] state in
        MainActor.assumeIsolated {
          guard let self, self.browsers[type]?.id == id else { return }
          switch state {
          case .waiting(let error):
            self.issues[type] = error.localizedDescription
          case .failed(let error):
            self.issues[type] = error.localizedDescription
            self.browsers.removeValue(forKey: type)?.browser.cancel()
            self.services.removeAll { $0.type == type }
          case .ready: self.issues.removeValue(forKey: type)
          default: break
          }
        }
      }
      issues.removeValue(forKey: type)
      browsers[type] = (id, browser)
      browser.start(queue: .main)
    }

    public func stop() {
      let active = browsers.values
      browsers.removeAll()
      for entry in active { entry.browser.cancel() }
      services.removeAll()
      issues.removeAll()
    }

    /// Resolves the advertised SRV hostname and port. The caller chooses whether to use the URL.
    public func resolve(_ service: Service) async throws -> URL {
      try Task.checkCancellation()
      guard let browserID = browsers[service.type]?.id, services.contains(service),
        case .service(let name, let type, let domain, let interface) = service.endpoint
      else {
        throw InferenceError.invalidRequest("Choose an advertised Bonjour service.")
      }
      let (results, continuation) = AsyncThrowingStream<URL, Error>.makeStream()
      let callback = Unmanaged.passRetained(ResolveCallback(continuation: continuation))
      var reference: DNSServiceRef?
      defer {
        if let reference { DNSServiceRefDeallocate(reference) }
        callback.release()
      }
      let status = DNSServiceResolve(
        &reference, 0, UInt32(clamping: interface?.index ?? 0), name, type, domain,
        { _, _, _, error, _, hostname, port, _, _, context in
          guard let context else { return }
          let reply = Unmanaged<ResolveCallback>.fromOpaque(context).takeUnretainedValue()
            .continuation
          guard error == kDNSServiceErr_NoError, let hostname else {
            reply.finish(throwing: DiscoveryError.resolveFailed(error))
            return
          }
          do {
            let url = try BonjourAddress.endpoint(
              host: String(cString: hostname), port: Int(UInt16(bigEndian: port)))
            reply.yield(url)
            reply.finish()
          } catch {
            reply.finish(throwing: error)
          }
        },
        callback.toOpaque()
      )
      guard status == kDNSServiceErr_NoError, let reference else {
        throw DiscoveryError.resolveFailed(status)
      }
      let scheduled = DNSServiceSetDispatchQueue(reference, .main)
      guard scheduled == kDNSServiceErr_NoError else {
        throw DiscoveryError.resolveFailed(scheduled)
      }
      let deadline = Task {
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        continuation.finish(throwing: DiscoveryError.timedOut)
      }
      defer { deadline.cancel() }
      var iterator = results.makeAsyncIterator()
      guard let url = try await iterator.next() else { throw CancellationError() }
      try Task.checkCancellation()
      guard browsers[service.type]?.id == browserID, services.contains(service) else {
        throw InferenceError.invalidResponse("The Bonjour service is no longer available.")
      }
      return url
    }

    private func setServices(_ results: Set<NWBrowser.Result>, type: String, runID id: UUID) {
      guard browsers[type]?.id == id else { return }
      let found = results.compactMap { result -> Service? in
        guard case .service(let name, _, let domain, _) = result.endpoint else { return nil }
        return Service(name: name, type: type, domain: domain, endpoint: result.endpoint)
      }
      services = (services.filter { $0.type != type } + found).sorted {
        ($0.name, $0.type, $0.domain) < ($1.name, $1.type, $1.domain)
      }
    }

    private final class ResolveCallback {
      let continuation: AsyncThrowingStream<URL, Error>.Continuation

      init(continuation: AsyncThrowingStream<URL, Error>.Continuation) {
        self.continuation = continuation
      }
    }

    private enum DiscoveryError: LocalizedError {
      case resolveFailed(DNSServiceErrorType)
      case timedOut

      var errorDescription: String? {
        switch self {
        case .resolveFailed(let code): "Bonjour resolution failed with DNS-SD error \(code)."
        case .timedOut: "Bonjour resolution timed out."
        }
      }
    }
  }
#endif
