import Foundation

/// QR / paste payload for the Send-to-JB link. Secrets live in this structure only long
/// enough to be written to the Keychain — they are never logged.
public struct JBLinkPayload: Equatable, Sendable {
  public var webhookURL: String
  public var webhookSecret: String
  public var githubToken: String
  public var repo: String

  public init(webhookURL: String, webhookSecret: String, githubToken: String, repo: String) {
    self.webhookURL = webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
    self.webhookSecret = webhookSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    self.githubToken = githubToken.trimmingCharacters(in: .whitespacesAndNewlines)
    // Empty repo stays empty so a merge can keep the existing Keychain value.
    self.repo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  public static let defaultRepo = "jorgeblas1988-code/glasses-ai-inbox"

  public var resolvedRepo: String { Self.normalizeRepo(repo) }
  public var owner: String { resolvedRepo.split(separator: "/").first.map(String.init) ?? "" }
  public var repoName: String { resolvedRepo.split(separator: "/").dropFirst().first.map(String.init) ?? "" }

  public var webhookURLOK: Bool {
    guard let url = URL(string: webhookURL), let scheme = url.scheme, scheme.hasPrefix("http") else { return false }
    return true
  }

  public var webhookReady: Bool { webhookURLOK && !webhookSecret.isEmpty }

  public var githubReady: Bool { !githubToken.isEmpty && !owner.isEmpty && !repoName.isEmpty }

  /// Short status lines for Settings: "Webhook ready" / "Webhook missing secret" / "GitHub ready" / "GitHub missing".
  public var webhookStatus: String {
    if webhookReady { return "Webhook ready" }
    if webhookURLOK && webhookSecret.isEmpty { return "Webhook missing secret" }
    if !webhookURLOK && !webhookSecret.isEmpty { return "Webhook missing URL" }
    return "Webhook missing"
  }

  public var githubStatus: String { githubReady ? "GitHub ready" : "GitHub missing" }

  /// Empty fields in `self` (the imported payload) keep the values from `existing`.
  public func merging(over existing: JBLinkPayload) -> JBLinkPayload {
    func pick(_ imported: String, _ existing: String) -> String {
      imported.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? existing : imported
    }
    return JBLinkPayload(
      webhookURL: pick(webhookURL, existing.webhookURL),
      webhookSecret: pick(webhookSecret, existing.webhookSecret),
      githubToken: pick(githubToken, existing.githubToken),
      repo: pick(repo, existing.repo)
    )
  }

  public static func normalizeRepo(_ raw: String) -> String {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? defaultRepo : t
  }

  /// Parses `{"v":1,"webhookURL":...,"webhookSecret":...,"githubToken":...,"repo":"owner/name"}`.
  public static func parse(_ raw: String) throws -> JBLinkPayload {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = trimmed.data(using: .utf8) else { throw JBLinkError.invalidJSON }
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw JBLinkError.invalidJSON
    }
    func str(_ keys: String...) -> String {
      for k in keys {
        if let s = obj[k] as? String { return s }
      }
      return ""
    }
    let payload = JBLinkPayload(
      webhookURL: str("webhookURL", "webhook_url", "url"),
      webhookSecret: str("webhookSecret", "webhook_secret", "secret"),
      githubToken: str("githubToken", "github_token", "token"),
      repo: str("repo")
    )
    if payload.webhookURL.isEmpty && payload.githubToken.isEmpty { throw JBLinkError.missingFields }
    return payload
  }

  public func maskedURL() -> String { Self.mask(webhookURL, keep: 18) }
  public func maskedSecret() -> String { Self.mask(webhookSecret, keep: 4) }
  public func maskedToken() -> String { Self.mask(githubToken, keep: 4) }

  public static func mask(_ value: String, keep: Int) -> String {
    let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return "" }
    if t.count <= keep { return "••••" }
    return "••••" + t.suffix(keep)
  }
}

public enum JBLinkError: LocalizedError, Equatable {
  case invalidJSON, missingFields
  public var errorDescription: String? {
    switch self {
    case .invalidJSON: return "That doesn't look like a JB link config. Paste the JSON or scan the QR again."
    case .missingFields: return "The config is missing the webhook URL and GitHub token."
    }
  }
}

/// Spoken "tell JB / ask JB" plus a simple split between quick questions and non-trivial requests.
public enum AssistantIntent {
  public static let tellPrefixes = [
    "tell jb", "ask jb", "send to jb", "message jb", "text jb", "tell jay bee", "ask jay bee",
    "tell j b", "ask j b",
    // Spanish (matched with accents and case folded, so "pregúntale" and "preguntale" both work)
    "dile a jb", "dile a jay bee", "dile a jota be", "dile a j b",
    "preguntale a jb", "preguntale a jay bee", "preguntale a jota be", "preguntale a j b",
    "manda a jb", "manda a jay bee", "manda a jota be",
    "mandale a jb", "enviale a jb", "avisale a jb", "avisa a jb", "escribele a jb", "mensaje a jb",
  ]

  /// If the utterance is a "tell/ask JB" command, returns the message text (which may be empty).
  public static func tellJBText(from utterance: String) -> String? {
    let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
    // Try the text as spoken, then without stray leading words ("uh, dile a JB…", "a tell JB…").
    var attempts = [trimmed]
    let denoised = CommandNoise.strip(trimmed)
    if denoised != trimmed, !denoised.isEmpty { attempts.append(denoised) }
    for text in attempts {
      // Case and accents are folded locale-neutrally; the drop below needs the same character count.
      let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
      let lower = folded.count == text.count ? folded : text.lowercased()
      for p in tellPrefixes.sorted(by: { $0.count > $1.count }) {
        guard lower.hasPrefix(p) else { continue }
        let after = text.dropFirst(p.count).trimmingCharacters(in: .whitespacesAndNewlines)
        if after.hasPrefix(",") {
          return String(after.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return after
      }
    }
    return nil
  }

  static let spanishTriggers = [
    "correo", "correos", "email", "recuerdame", "recuerdame que", "recordatorio", "recordarme",
    "envia", "enviar", "enviale", "manda", "mandar", "mandale", "mensaje", "escribe", "redacta", "borrador",
    "seguimiento", "llama a", "llamale", "agenda", "agendar", "programa una", "programar",
  ]

  /// Quick look-at-this questions stay with the selected AI. Longer or action-y requests can go to JB.
  public static func isNonTrivial(_ text: String) -> Bool {
    if tellJBText(from: text) != nil { return true }
    let folded = fold(text)
    if folded.isEmpty { return false }
    let quick = [
      "what am i looking at", "what am i looking at now",
      "what's that", "whats that", "what is that",
      "what's this", "whats this", "what is this",
      "what color is that", "what color is this",
      "describe this", "describe that", "what do you see",
      "read that", "read this", "read it",
      "que es eso", "que es esto", "que estoy viendo", "que estoy mirando", "que ves",
      "describe esto", "describe eso", "lee esto", "lee eso", "de que color es esto", "de que color es eso",
    ]
    if quick.contains(where: { folded == $0 || folded.hasPrefix($0 + " ") }) { return false }
    let triggers = ["email", "remind", "schedule", "message", "write", "draft", "follow up", "follow-up", "call him", "call her", "send them", "send him", "send her"]
    if triggers.contains(where: { folded.contains($0) }) { return true }
    // Spanish action words are matched as whole words/phrases ("manda un correo", "recuérdame…", "envía…").
    let padded = " " + folded + " "
    if spanishTriggers.contains(where: { padded.contains(" " + $0 + " ") }) { return true }
    return folded.split(whereSeparator: { $0.isWhitespace }).count >= 12
  }

  public static func fold(_ text: String) -> String {
    let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    let scalars = folded.unicodeScalars.map { CharacterSet.alphanumerics.union(.whitespaces).contains($0) ? Character($0) : " " }
    return String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
  }
}

/// A reply waiting to be (or already) spoken, parsed from replies/latest.json.
public struct JBReply: Equatable, Sendable, Identifiable {
  public var requestId: UUID
  public var text: String
  public var id: UUID { requestId }

  public init(requestId: UUID, text: String) {
    self.requestId = requestId
    self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  public static func parse(_ data: Data) -> [JBReply] {
    guard let obj = try? JSONSerialization.jsonObject(with: data) else { return [] }
    if let arr = obj as? [Any] {
      return arr.compactMap { item in
        guard let d = item as? [String: Any] else { return nil }
        return parseOne(d)
      }
    }
    guard let dict = obj as? [String: Any] else { return [] }
    if let arr = dict["replies"] as? [Any] {
      return arr.compactMap { item in
        guard let d = item as? [String: Any] else { return nil }
        return parseOne(d)
      }
    }
    if let one = parseOne(dict) { return [one] }
    return []
  }

  private static func parseOne(_ d: [String: Any]) -> JBReply? {
    let idRaw = (d["requestId"] ?? d["request_id"] ?? d["id"]) as? String
    let text = ((d["text"] ?? d["message"] ?? d["reply"]) as? String) ?? ""
    guard let idRaw, let id = UUID(uuidString: idRaw) else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return JBReply(requestId: id, text: trimmed)
  }
}

public struct JBPendingRequest: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var type: String
  public var text: String
  public var sentAt: Date
  public var expiresAt: Date

  public init(id: UUID = UUID(), type: String, text: String, sentAt: Date = Date(), expiresAt: Date? = nil) {
    self.id = id
    self.type = type
    self.text = text
    self.sentAt = sentAt
    self.expiresAt = expiresAt ?? sentAt.addingTimeInterval(15 * 60)
  }

  public var isExpired: Bool { Date() >= expiresAt }
}

public struct JBInboxItem: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var requestId: UUID
  public var text: String
  public var receivedAt: Date

  public init(id: UUID = UUID(), requestId: UUID, text: String, receivedAt: Date = Date()) {
    self.id = id
    self.requestId = requestId
    self.text = text
    self.receivedAt = receivedAt
  }
}
