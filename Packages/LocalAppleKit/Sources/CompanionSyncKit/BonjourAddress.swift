import CoreKit
import Foundation

enum BonjourAddress {
  static func endpoint(host: String, port: Int) throws -> URL {
    guard (1...65_535).contains(port) else {
      throw InferenceError.invalidResponse("Bonjour returned an invalid port.")
    }
    let name = host.hasSuffix(".") ? String(host.dropLast()) : host
    let kind = LocalNetworkAddress.classify(name)
    guard kind == .privateIP || kind == .multicastDNS else { throw invalidHost }
    var components = URLComponents()
    components.scheme = "http"
    components.host = name.contains(":") ? "[\(name)]" : name
    components.port = port
    components.path = "/v1"
    guard let url = components.url else { throw invalidHost }
    return url
  }

  private static let invalidHost = InferenceError.invalidResponse(
    "Bonjour must advertise a .local hostname or a private-network address.")
}
