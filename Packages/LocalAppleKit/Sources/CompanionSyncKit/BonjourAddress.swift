import CoreKit
import Darwin
import Foundation

enum BonjourAddress {
  static func endpoint(host: String, port: Int) throws -> URL {
    guard (1...65_535).contains(port) else {
      throw InferenceError.invalidResponse("Bonjour returned an invalid port.")
    }
    let name = host.hasSuffix(".") ? String(host.dropLast()) : host
    let labels = name.lowercased().split(separator: ".", omittingEmptySubsequences: false)
    let isLocalName =
      name.utf8.count <= 253 && labels.count > 1 && labels.last == "local"
      && labels.allSatisfy { label in
        (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
          && label.utf8.allSatisfy { byte in
            byte == 45 || (48...57).contains(byte) || (97...122).contains(byte)
          }
      }

    var ipv4 = in_addr()
    var ipv6 = in6_addr()
    var address = name
    if inet_pton(AF_INET, name, &ipv4) == 1 {
      let value = UInt32(bigEndian: ipv4.s_addr)
      guard
        value >> 24 == 10 || value >> 20 == 0xAC1 || value >> 16 == 0xC0A8
          || value >> 16 == 0xA9FE
      else { throw invalidHost }
    } else if inet_pton(AF_INET6, name, &ipv6) == 1 {
      let isPrivate = withUnsafeBytes(of: ipv6) { bytes in
        bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)
      }
      guard isPrivate else { throw invalidHost }
      address = "[\(name)]"
    } else {
      guard isLocalName else { throw invalidHost }
    }
    var components = URLComponents()
    components.scheme = "http"
    components.host = address
    components.port = port
    components.path = "/v1"
    guard let url = components.url else { throw invalidHost }
    return url
  }

  private static let invalidHost = InferenceError.invalidResponse(
    "Bonjour must advertise a .local hostname or a private-network address.")
}
