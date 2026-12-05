import Foundation

/// Names Apple's recognizer has been heard to use for the configured wake phrase
/// (e.g. “Elsie” and “Kelsey” for “Ozzy”), captured by Settings → Train wake phrase.
public struct WakeAliasBank: Codable, Equatable, Sendable {
  public var phrase: String
  public var names: [String]

  public init(phrase: String, names: [String] = []) {
    self.phrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
    self.names = Self.deduped(names)
  }

  /// Names that apply to this configured phrase. Empty if the bank was trained for a different one.
  public func names(for configured: String) -> [String] {
    phraseMatches(configured) ? names : []
  }

  public func phraseMatches(_ configured: String) -> Bool {
    WakeDetection.canonical(phrase) == WakeDetection.canonical(configured)
  }

  public func adding(_ name: String) -> WakeAliasBank {
    var next = names
    next.append(name)
    return WakeAliasBank(phrase: phrase, names: next)
  }

  public func removing(_ name: String) -> WakeAliasBank {
    let key = WakeWordMatcher.normalize(name)
    return WakeAliasBank(phrase: phrase, names: names.filter { WakeWordMatcher.normalize($0) != key })
  }

  /// The name after a hey/oye opener in a training or live transcript.
  /// “Hey Elsie what do you see” → “Elsie”; “Hey Elsie” → “Elsie”; “Hey” → nil.
  public static func namePart(in transcript: String, configured: String? = nil) -> String? {
    _ = configured
    let raw = WakeWordMatcher.words(in: transcript)
    let norm = raw.map { WakeWordMatcher.normalize($0) }
    guard let i = norm.firstIndex(where: { WakeVariants.isOpener($0) }) else { return nil }
    guard i + 1 < raw.count else { return nil }
    let name = raw[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
    let key = WakeWordMatcher.normalize(name)
    guard !key.isEmpty, !WakeVariants.isOpener(key) else { return nil }
    return name
  }

  /// Exact, or one typo on a 4+ letter name with the same first letter.
  public static func isNearExact(_ heard: String, alias: String) -> Bool {
    let h = WakeWordMatcher.normalize(heard)
    let a = WakeWordMatcher.normalize(alias)
    guard !h.isEmpty, !a.isEmpty else { return false }
    if h == a { return true }
    guard h.first == a.first else { return false }
    let dist = WakeWordMatcher.levenshtein(h, a)
    if max(h.count, a.count) >= 4, abs(h.count - a.count) <= 1, dist <= 1 { return true }
    return false
  }

  private static func deduped(_ names: [String]) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for n in names {
      let t = n.trimmingCharacters(in: .whitespacesAndNewlines)
      let k = WakeWordMatcher.normalize(t)
      guard !k.isEmpty, seen.insert(k).inserted else { continue }
      out.append(t)
    }
    return out
  }
}

/// When a hey/oye opener is followed by a word that does not wake, wait this long then try Grok STT.
public enum UnmatchedOpenerPolicy {
  public static let wait: TimeInterval = 1.5

  /// Non-empty name after the opener, if any.
  public static func followingName(in transcript: String) -> String? {
    WakeAliasBank.namePart(in: transcript)
  }
}
