import Foundation

/// Finds a custom wake phrase inside a (possibly still-changing) speech transcript and returns
/// everything the user said after it. Pure Foundation so it can be unit-tested anywhere.
///
/// Speech recognisers are sloppy with invented words, so matching is tolerant:
///  * case, punctuation and accents are ignored
///  * words may be split or merged ("hey glasses" vs "heyglasses")
///  * small spelling differences are accepted (edit distance 1 for 5-7 letters, 2 for 8+)
///  * a leading "hay" is treated as "hey"
public struct WakeWordMatcher: Sendable {
  public struct Match: Equatable, Sendable {
    /// The words spoken after the wake phrase (original spelling), joined with spaces.
    public let remainder: String
    /// Index (in the transcript's word list) of the first word after the wake phrase.
    public let wordIndexAfter: Int
  }

  public let phrase: String
  private let phraseWords: [String]
  private let phraseJoined: String

  public init(phrase: String) {
    self.phrase = phrase
    let words = Self.words(in: phrase).map { Self.normalize($0) }.filter { !$0.isEmpty }
    self.phraseWords = Self.fixHey(words)
    self.phraseJoined = self.phraseWords.joined()
  }

  public var isValid: Bool { !phraseJoined.isEmpty }

  /// Returns the LAST occurrence of the wake phrase in `transcript`, or nil.
  public func lastMatch(in transcript: String) -> Match? {
    guard isValid else { return nil }
    let raw = Self.words(in: transcript)
    let norm = Self.fixHey(raw.map { Self.normalize($0) })
    guard !norm.isEmpty else { return nil }

    var best: (start: Int, end: Int)?
    var i = 0
    while i < norm.count {
      var found: (end: Int, dist: Int)?
      let maxSpan = phraseWords.count + 1
      for span in 1...maxSpan where i + span <= norm.count {
        let joined = norm[i..<(i + span)].joined()
        if joined.isEmpty { continue }
        let dist = Self.levenshtein(joined, phraseJoined)
        if dist <= Self.allowedDistance(for: phraseJoined.count) {
          if found == nil || dist < found!.dist { found = (i + span, dist) }
        }
      }
      if let f = found { best = (i, f.end) }
      i += 1
    }
    guard let b = best else { return nil }
    let remainder = raw[b.end...].joined(separator: " ")
    return Match(remainder: remainder.trimmingCharacters(in: .whitespacesAndNewlines), wordIndexAfter: b.end)
  }

  // MARK: - Helpers (internal for tests)

  static func words(in text: String) -> [String] {
    text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
  }

  static func normalize(_ word: String) -> String {
    let folded = word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
  }

  static func fixHey(_ words: [String]) -> [String] {
    guard let first = words.first, first == "hay" || first == "hei" else { return words }
    return ["hey"] + words.dropFirst()
  }

  static func allowedDistance(for length: Int) -> Int {
    if length >= 8 { return 2 }
    if length >= 5 { return 1 }
    return 0
  }

  static func levenshtein(_ a: String, _ b: String) -> Int {
    let a = Array(a), b = Array(b)
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var prev = Array(0...b.count)
    for i in 1...a.count {
      var cur = [i] + Array(repeating: 0, count: b.count)
      for j in 1...b.count {
        let cost = a[i - 1] == b[j - 1] ? 0 : 1
        cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
      }
      prev = cur
    }
    return prev[b.count]
  }
}
