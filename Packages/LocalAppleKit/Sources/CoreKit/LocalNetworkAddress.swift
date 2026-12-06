import Darwin
import Foundation

package enum LocalNetworkAddress {
  case privateIP, loopback, sharedIPv4, multicastDNS

  package static func isLANEndpoint(_ url: URL) -> Bool {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
      let host = parts.host
    else { return false }
    let name =
      host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    return classify(name) != nil
  }

  package static func classify(_ host: String) -> Self? {
    guard !host.utf8.contains(0) else { return nil }
    var ipv4 = in_addr()
    if inet_pton(AF_INET, host, &ipv4) == 1 {
      let value = UInt32(bigEndian: ipv4.s_addr)
      if value >> 24 == 10 || value >> 20 == 0xAC1 || value >> 16 == 0xC0A8 {
        return .privateIP
      }
      if value >> 24 == 127 { return .loopback }
      if value >> 22 == 0x191 { return .sharedIPv4 }
      return nil
    }

    var ipv6 = in6_addr()
    if inet_pton(AF_INET6, host, &ipv6) == 1 {
      var metadata = in6_addr()
      _ = inet_pton(AF_INET6, "fd00:ec2::254", &metadata)
      let isMetadata = withUnsafeBytes(of: metadata) { address in
        withUnsafeBytes(of: ipv6) { $0.elementsEqual(address) }
      }
      guard !isMetadata else { return nil }
      return withUnsafeBytes(of: ipv6) { bytes in
        if bytes[0] & 0xFE == 0xFC { return .privateIP }
        if bytes.last == 1 && bytes.dropLast().allSatisfy({ $0 == 0 }) { return .loopback }
        return nil
      }
    }

    let name = host.hasSuffix(".") ? host.dropLast() : host[...]
    if name.lowercased() == "localhost" { return .loopback }
    let labels = name.utf8.split(separator: 46, omittingEmptySubsequences: false)
    guard name.utf8.count <= 253, labels.count > 1,
      let last = labels.last, String(decoding: last, as: UTF8.self).lowercased() == "local",
      labels.allSatisfy({ label in
        (1...63).contains(label.count) && label.first != 45 && label.last != 45
          && label.allSatisfy { byte in
            byte == 45 || (48...57).contains(byte) || (65...90).contains(byte)
              || (97...122).contains(byte)
          }
      })
    else { return nil }
    return .multicastDNS
  }
}
