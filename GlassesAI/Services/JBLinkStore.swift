import Foundation

/// Keychain-backed Send-to-JB config. Secrets are never written to UserDefaults, the
/// repo, or the log (only masked suffixes are shown in Settings).
enum JBLinkStore {
  static let webhookURLAccount = "jb-webhook-url"
  static let webhookSecretAccount = "jb-webhook-secret"
  static let githubTokenAccount = "jb-github-token"
  static let repoAccount = "jb-repo"

  static func load() -> JBLinkPayload {
    JBLinkPayload(
      webhookURL: KeychainStore.get(account: webhookURLAccount) ?? "",
      webhookSecret: KeychainStore.get(account: webhookSecretAccount) ?? "",
      githubToken: KeychainStore.get(account: githubTokenAccount) ?? "",
      repo: KeychainStore.get(account: repoAccount) ?? JBLinkPayload.defaultRepo
    )
  }

  static func save(_ payload: JBLinkPayload) throws {
    try KeychainStore.set(payload.webhookURL, account: webhookURLAccount)
    try KeychainStore.set(payload.webhookSecret, account: webhookSecretAccount)
    try KeychainStore.set(payload.githubToken, account: githubTokenAccount)
    try KeychainStore.set(payload.repo, account: repoAccount)
  }

  static func importJSON(_ raw: String) throws -> JBLinkPayload {
    let imported = try JBLinkPayload.parse(raw)
    let merged = imported.merging(over: load())
    try save(merged)
    return merged
  }

  static func saveSecret(_ secret: String) throws {
    var current = load()
    current.webhookSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
    try save(current)
  }

  static func clear() {
    KeychainStore.delete(account: webhookURLAccount)
    KeychainStore.delete(account: webhookSecretAccount)
    KeychainStore.delete(account: githubTokenAccount)
    KeychainStore.delete(account: repoAccount)
  }
}
