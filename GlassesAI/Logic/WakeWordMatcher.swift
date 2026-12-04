import Foundation

/// Finds a custom wake phrase inside a (possibly still-changing) speech transcript and returns
/// everything the user said after it. Pure Foundation so it can be unit-tested anywhere.
///
/// Speech recognisers are sloppy with invented words, so matching is tolerant:
///  * case, punctuation and accents are ignored
///  * words may be split or merged ("hey glasses" vs "heyglasses")
///  * small spelling differences are accepted (edit distance 1 for 5-7 letters, 2 for 8+)
///  * a leading "hay" is treated as "hey"; Spanish openers ("oye", "ey") count as "hey" anywhere
///  * letter initialisms are matched against spoken letter names ("Hey JB" = "hey jay bee")
///    and common confusions of the same length ("hey JV", "a JB")
///  * Spanish letter names also collapse ("jota be", "yei bi") so "ey jota be" / "oye JB" wake it too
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
  private let phraseStartsWithHey: Bool

  public init(phrase: String) {
    self.phrase = phrase
    let raw = Self.words(in: phrase)
    let normalized = raw.map { Self.normalize($0) }.filter { !$0.isEmpty }
    self.phraseStartsWithHey = normalized.first == "hey" || normalized.first == "hay" || normalized.first == "hei"
    self.phraseWords = Self.preparedTokens(raw, allowHeyAliases: false).map(\.text)
    self.phraseJoined = self.phraseWords.joined()
  }

  public var isValid: Bool { !phraseJoined.isEmpty }

  /// Returns the LAST occurrence of the wake phrase in `transcript`, or nil.
  public func lastMatch(in transcript: String) -> Match? {
    guard isValid else { return nil }
    let raw = Self.words(in: transcript)
    let tokens = Self.preparedTokens(raw, allowHeyAliases: phraseStartsWithHey)
    guard !tokens.isEmpty else { return nil }

    var bestEnd: Int?
    var i = 0
    while i < tokens.count {
      let maxSpan = phraseWords.count + 2
      for span in 1...maxSpan where i + span <= tokens.count {
        let window = tokens[i..<(i + span)].map(\.text)
        if Self.tokensMatch(window, phrase: phraseWords, phraseJoined: phraseJoined) {
          bestEnd = tokens[i + span - 1].rawEnd
          break
        }
      }
      i += 1
    }
    guard let rawEnd = bestEnd else { return nil }
    let remainder = raw[rawEnd...].joined(separator: " ")
    return Match(remainder: remainder.trimmingCharacters(in: .whitespacesAndNewlines), wordIndexAfter: rawEnd)
  }

  /// If the transcript contains the wake phrase, returns the words after it; otherwise
  /// returns the original transcript unchanged.
  public func strippingPrefix(_ transcript: String) -> String {
    lastMatch(in: transcript)?.remainder ?? transcript.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - Helpers (internal for tests)

  struct PreparedToken {
    var text: String
    var rawEnd: Int
  }

  static func words(in text: String) -> [String] {
    text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
  }

  static func normalize(_ word: String) -> String {
    let folded = word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
  }

  static let heyAliases: Set<String> = ["hey", "hay", "hei", "a", "ay", "eh", "oye", "ey", "ei"]

  /// Spanish openers that are safe to read as "hey" at any position (only used when the phrase starts with "hey").
  static let spanishHeyAliases: Set<String> = ["oye", "ey", "ei"]

  /// Spoken English letter names (and a few STT spellings) used to collapse "jay bee" → "jb".
  static let letterNames: [String: Character] = [
    "ay": "a",
    "bee": "b",
    "cee": "c", "see": "c", "sea": "c",
    "dee": "d",
    "ee": "e",
    "ef": "f", "eff": "f",
    "gee": "g", "jee": "g",
    "aitch": "h", "haitch": "h",
    "eye": "i", "aye": "i",
    "jay": "j",
    "kay": "k",
    "el": "l", "ell": "l",
    "em": "m", "emm": "m",
    "en": "n", "enn": "n",
    "oh": "o", "owe": "o",
    "pee": "p", "pea": "p",
    "cue": "q", "queue": "q",
    "are": "r", "ar": "r",
    "ess": "s", "es": "s",
    "tee": "t", "tea": "t",
    "you": "u", "yu": "u",
    "vee": "v",
    "ex": "x", "eks": "x",
    "why": "y", "wye": "y",
    "zee": "z", "zed": "z",
    // Spanish letter names and how English-trained recognisers spell them.
    "jota": "j", "yei": "j", "yey": "j", "jei": "j", "yay": "j",
    "be": "b", "bi": "b", "ve": "v",
  ]

  static func preparedTokens(_ rawWords: [String], allowHeyAliases: Bool) -> [PreparedToken] {
    var items: [PreparedToken] = []
    for (i, w) in rawWords.enumerated() {
      let n = normalize(w)
      if !n.isEmpty { items.append(PreparedToken(text: n, rawEnd: i + 1)) }
    }
    if allowHeyAliases {
      for i in items.indices where spanishHeyAliases.contains(items[i].text) { items[i].text = "hey" }
    }
    if let first = items.first {
      if allowHeyAliases, heyAliases.contains(first.text) {
        items[0].text = "hey"
      } else if first.text == "hay" || first.text == "hei" {
        items[0].text = "hey"
      }
    }
    return collapseSpokenLetters(items)
  }

  /// Merges a run of spoken letter names and single-letter tokens into one initialism ("jay" "bee" → "jb").
  static func collapseSpokenLetters(_ items: [PreparedToken]) -> [PreparedToken] {
    var out: [PreparedToken] = []
    var run = ""
    var runEnd = 0
    func flush() {
      if !run.isEmpty {
        out.append(PreparedToken(text: run, rawEnd: runEnd))
        run = ""
      }
    }
    for item in items {
      if item.text.count == 1, let ch = item.text.first, ch.isLetter {
        run.append(ch)
        runEnd = item.rawEnd
      } else if let ch = letterNames[item.text] {
        run.append(ch)
        runEnd = item.rawEnd
      } else {
        flush()
        out.append(item)
      }
    }
    flush()
    return out
  }

  static func tokensMatch(_ window: [String], phrase: [String], phraseJoined: String) -> Bool {
    let windowJoined = window.joined()
    if windowJoined == phraseJoined { return true }

    let initialismPhrase = phrase.count >= 2 && phrase[0] == "hey" && (2...3).contains(phrase[phrase.count - 1].count)

    if window.count == phrase.count {
      let pairsMatch = zip(window, phrase).allSatisfy { w, p in
        if w == p { return true }
        // Only allow a one-letter typo on the initialism itself ("jb" vs "jv"), not on ordinary short words ("go" vs "no").
        if initialismPhrase, p.count <= 3, w.count == p.count, levenshtein(w, p) == 1 { return true }
        return levenshtein(w, p) <= allowedDistance(for: max(w.count, p.count))
      }
      if pairsMatch { return true }
    }

    let dist = levenshtein(windowJoined, phraseJoined)
    if dist == 0 { return true }
    // "heyjb" vs "heyjv" is OK; "okgo" vs "okno" is not; "heyjob" vs "heyjb" differs in length.
    if initialismPhrase, phraseJoined.count <= 8 {
      return windowJoined.count == phraseJoined.count && dist <= 1
    }
    return dist <= allowedDistance(for: phraseJoined.count)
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
