import Foundation

#if canImport(Security)
  import Security
#endif

public protocol SecretStore: Sendable {
  func secret(for account: String) async throws -> String?
  func store(_ secret: String, for account: String) async throws
  func removeSecret(for account: String) async throws
}

public actor InMemorySecretStore: SecretStore {
  private var secrets: [String: String]

  public init(secrets: [String: String] = [:]) {
    self.secrets = secrets
  }

  public func secret(for account: String) -> String? { secrets[account] }
  public func store(_ secret: String, for account: String) { secrets[account] = secret }
  public func removeSecret(for account: String) { secrets.removeValue(forKey: account) }
}

#if canImport(Security)
  public actor KeychainSecretStore: SecretStore {
    public struct KeychainError: LocalizedError, Sendable {
      public let status: OSStatus

      public var errorDescription: String? {
        let message = SecCopyErrorMessageString(status, nil) as String?
        return message ?? "Keychain returned status \(status)."
      }
    }

    private let service: String

    public init(service: String) {
      self.service = service
    }

    public func secret(for account: String) throws -> String? {
      var query = query(for: account)
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      query[kSecReturnData as String] = true
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess else { throw KeychainError(status: status) }
      guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
        throw KeychainError(status: errSecDecode)
      }
      return value
    }

    public func store(_ secret: String, for account: String) throws {
      let query = query(for: account)
      var values: [String: Any] = [kSecValueData as String: Data(secret.utf8)]
      #if !os(macOS)
        values[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      #endif
      let updated = SecItemUpdate(query as CFDictionary, values as CFDictionary)
      if updated == errSecSuccess { return }
      guard updated == errSecItemNotFound else { throw KeychainError(status: updated) }

      let item = query.merging(values) { _, value in value }
      let inserted = SecItemAdd(item as CFDictionary, nil)
      if inserted == errSecDuplicateItem {
        let retried = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        guard retried == errSecSuccess else { throw KeychainError(status: retried) }
        return
      }
      guard inserted == errSecSuccess else { throw KeychainError(status: inserted) }
    }

    public func removeSecret(for account: String) throws {
      let status = SecItemDelete(query(for: account) as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw KeychainError(status: status)
      }
    }

    private func query(for account: String) -> [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
      ]
    }
  }
#endif
