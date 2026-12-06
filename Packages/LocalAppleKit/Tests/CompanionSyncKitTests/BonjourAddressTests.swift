import CoreKit
import Foundation
import Testing

@testable import CompanionSyncKit

struct BonjourAddressTests {
  @Test(arguments: [
    "studio.local.", "nas-1.LOCAL", "10.1.2.3", "172.31.0.1", "192.168.0.1", "fd00::1",
  ])
  func acceptsLocalNamesAndPrivateAddresses(_ host: String) throws {
    let endpoint = try BonjourAddress.endpoint(host: host, port: 11_434)
    #expect(endpoint.scheme == "http")
    #expect(endpoint.port == 11_434)
    #expect(endpoint.path == "/v1")
    #expect(endpoint.host != nil)
  }

  @Test(arguments: [
    "example.com.", "studio.local.evil", "8.8.8.8", "127.0.0.1", "172.32.0.1",
    "::ffff:192.168.0.1", "studio..local", "user@studio.local",
    "169.254.1.2", "169.254.169.254", "169.254.170.2", "fd00:ec2::254",
    "FD00:0EC2:0:0:0:0:0:0254", "fe80::1", "febf::1",
  ])
  func rejectsUntrustedHosts(_ host: String) {
    #expect(throws: InferenceError.self) { try BonjourAddress.endpoint(host: host, port: 11_434) }
  }

  @Test(arguments: [0, 65_536])
  func rejectsInvalidPorts(_ port: Int) {
    #expect(throws: InferenceError.invalidResponse("Bonjour returned an invalid port.")) {
      try BonjourAddress.endpoint(host: "studio.local", port: port)
    }
  }
}
