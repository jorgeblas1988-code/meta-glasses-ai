import Foundation
import Security

/// Minimal Keychain wrapper for the two API keys. Keys are NEVER hardcoded, never written to
/// UserDefaults and never logged. They are readable after the first unlock so the assistant keeps
/// working with the phone locked in your pocket.
enum KeychainStore {
  private static let service = "com.jorgeblas.glassesai.apikeys"

  enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)
    var errorDescription: String? {
      switch self { case .unexpectedStatus(let s): return "Keychain error \(s)" }
    }
  }

  static func set(_ value: String, account: String) throws {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { delete(account: account); return }
    let data = Data(trimmed.utf8)
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    let update: [String: Any] = [kSecValueData as String: data]
    var status = SecItemUpdate(base as CFDictionary, update as CFDictionary)
    if status == errSecItemNotFound {
      var add = base
      add[kSecValueData as String] = data
      add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(add as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
  }

  static func get(account: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var out: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
          let data = out as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func delete(account: String) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
  }

  static func hasValue(account: String) -> Bool { get(account: account) != nil }

  /// "••••1234" style hint so the settings screen can show a key is stored without revealing it.
  static func maskedHint(account: String) -> String? {
    guard let v = get(account: account), v.count >= 4 else { return nil }
    return "••••" + v.suffix(4)
  }
}
