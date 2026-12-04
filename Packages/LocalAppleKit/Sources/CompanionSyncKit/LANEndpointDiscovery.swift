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
    @ObservationIgnored private var browsers: [NWBrowser] = []
    @ObservationIgnored private var runID: UUID?

    public init(serviceTypes: [String] = defaultServiceTypes) {
      self.serviceTypes = serviceTypes
    }

    public func start() {
      guard browsers.isEmpty else { return }
      let id = UUID()
      runID = id
      issues = [:]
      for serviceType in serviceTypes {
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: "local."), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
          // The browser delivers callbacks on its start queue, DispatchQueue.main.
          MainActor.assumeIsolated { self?.setServices(results, type: serviceType, runID: id) }
        }
        browser.stateUpdateHandler = { [weak self] state in
          MainActor.assumeIsolated {
            guard let self, self.runID == id else { return }
            switch state {
            case .waiting(let error), .failed(let error):
              self.issues[serviceType] = error.localizedDescription
            case .ready: self.issues.removeValue(forKey: serviceType)
            default: break
            }
          }
        }
        browsers.append(browser)
        browser.start(queue: .main)
      }
    }

    public func stop() {
      runID = nil
      for browser in browsers { browser.cancel() }
      browsers.removeAll()
      services.removeAll()
      issues.removeAll()
    }

    /// Resolves the advertised SRV hostname and port. The caller chooses whether to use the URL.
    public func resolve(_ service: Service) async throws -> URL {
      guard case .service(let name, let type, let domain, let interface) = service.endpoint else {
        throw InferenceError.invalidRequest("Choose an advertised Bonjour service.")
      }
      let (results, continuation) = AsyncThrowingStream<URL, Error>.makeStream()
      let callback = ResolveCallback(continuation: continuation)
      var reference: DNSServiceRef?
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
          var components = URLComponents()
          components.scheme = "http"
          components.host = String(cString: hostname).trimmingCharacters(
            in: CharacterSet(charactersIn: "."))
          components.port = Int(UInt16(bigEndian: port))
          components.path = "/v1"
          if let url = components.url {
            reply.yield(url)
            reply.finish()
          } else {
            reply.finish(
              throwing: InferenceError.invalidResponse("Bonjour returned an invalid hostname."))
          }
        },
        Unmanaged.passUnretained(callback).toOpaque()
      )
      guard status == kDNSServiceErr_NoError, let reference else {
        throw DiscoveryError.resolveFailed(status)
      }
      defer {
        DNSServiceRefDeallocate(reference)
        withExtendedLifetime(callback) {}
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
      return url
    }

    private func setServices(_ results: Set<NWBrowser.Result>, type: String, runID id: UUID) {
      guard runID == id else { return }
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
