import Foundation

/// Fuzzy matching, auto-generated spellings, and phonetic comparison for custom wake phrases.
/// Built-in Jarvis / JB aliases stay in `WakeDetection`; this layer gives every custom phrase
/// the same kind of tolerance (and known extra spellings for common names like Ozzy).
public enum WakeVariants {
  /// Minimum score (0...1) to accept a fuzzy custom match. Tuned so "hey ozzie" / "hey aussie"
  /// wake "Hey Ozzy", while "hey", "hey you", "easy", and "hey easy" do not.
  public static let matchThreshold: Double = 0.78

  /// Slightly lower floor used only for 🔎 almost-wake logs (not for actually waking).
  public static let nearMissThreshold: Double = 0.45

  /// Extra spellings of the name / tail (no opener) for names people often invent for a wake word.
  /// Keys and values are compared after `WakeWordMatcher.normalize` (lowercase, no punctuation).
  public static let knownTails: [String: [String]] = [
    "ozzy": ["ozzie", "ozzi", "osi", "ossie", "aussie", "oze", "oz e", "ozie", "ozy", "ozzi", "oz zi", "ausee", "ausie"],
  ]

  /// Phrases to try in addition to the exact configured string (openers, known tails, simple typo forms).
  public static func phrases(for configured: String) -> [String] {
    let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    var seen = Set<String>()
    var out: [String] = []
    func add(_ p: String) {
      let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
      let k = WakeDetection.canonical(t)
      guard !t.isEmpty, !k.isEmpty, seen.insert(k).inserted else { return }
      out.append(t)
    }
    add(trimmed)
    let parts = openerAndTail(trimmed)
    for opener in Self.openers(startingWith: parts.opener) {
      add(join(opener: opener, tail: parts.tailDisplay.isEmpty ? parts.tail : parts.tailDisplay))
      for tail in tailVariants(parts.tail) {
        add(join(opener: opener, tail: tail))
      }
    }
    // Merged form ("heyozzy") so a recognizer that drops the space still matches as a phrase.
    if !parts.tail.isEmpty {
      for opener in Self.openers(startingWith: parts.opener) {
        add((opener + parts.tail))
      }
    }
    return out
  }

  /// Strings to bias `SFSpeechRecognitionRequest.contextualStrings` (and Grok STT keyterms).
  public static func contextualStrings(for configured: String, learnedNames: [String] = []) -> [String] {
    var out = phrases(for: configured)
    let parts = openerAndTail(configured)
    if !parts.tailDisplay.isEmpty { out.append(parts.tailDisplay) }
    for t in tailVariants(parts.tail) { out.append(t) }
    for name in learnedNames {
      let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !n.isEmpty else { continue }
      out.append(n)
      if !parts.opener.isEmpty {
        out.append("Hey \(n)")
        out.append("Oye \(n)")
      }
    }
    var seen = Set<String>()
    return out.filter { seen.insert($0.lowercased()).inserted && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }

  /// Split "Hey Ozzy" → opener "hey" and tail "ozzy" (normalized), plus the original tail spelling.
  public static func openerAndTail(_ phrase: String) -> (opener: String, tail: String, tailDisplay: String) {
    let raw = WakeWordMatcher.words(in: phrase).filter { !WakeWordMatcher.normalize($0).isEmpty }
    guard let first = raw.first else { return ("", "", "") }
    let n0 = WakeWordMatcher.normalize(first)
    if isOpener(n0) {
      let rest = raw.dropFirst()
      return (n0, rest.map { WakeWordMatcher.normalize($0) }.joined(), rest.joined(separator: " "))
    }
    return ("", raw.map { WakeWordMatcher.normalize($0) }.joined(), raw.joined(separator: " "))
  }

  public static func isOpener(_ normalizedWord: String) -> Bool {
    WakeWordMatcher.heyAliases.contains(normalizedWord) || WakeWordMatcher.spanishHeyAliases.contains(normalizedWord)
  }

  /// Best score of a heard window against the configured custom phrase (0...1).
  public static func score(heard: String, configured: String) -> Double {
    let cfg = openerAndTail(configured)
    let heardParts = openerAndTail(heard)
    // Require the same kind of opener when the configured phrase has one, so "easy" alone never wakes "Hey Ozzy".
    if !cfg.opener.isEmpty {
      guard !heardParts.opener.isEmpty else { return 0 }
    }
    let heardTail = heardParts.tail
    let targetTail = cfg.tail
    guard !targetTail.isEmpty else {
      return WakeDetection.similarity(WakeDetection.canonical(heard), WakeDetection.canonical(configured))
    }
    if heardTail.isEmpty { return 0 }
    return tailScore(heard: heardTail, target: targetTail)
  }

  /// Score just the name / tail (already normalized, no spaces).
  public static func tailScore(heard: String, target: String) -> Double {
    let h = WakeWordMatcher.normalize(heard)
    let t = WakeWordMatcher.normalize(target)
    guard !h.isEmpty, !t.isEmpty else { return 0 }
    if h == t { return 1 }
    var best = WakeDetection.similarity(h, t)
    if isKnownVariant(h, of: t) || isKnownVariant(t, of: h) {
      best = max(best, 0.9)
    }
    if phoneticKey(h) == phoneticKey(t), firstLettersCompatible(h, t),
       h.count >= 3, t.count >= 3, WakeDetection.similarity(h, t) >= 0.4 {
      best = max(best, 0.84)
    }
    // Two-syllable names that end in an "-ee" sound (Ozzy, Elsie, Kelsey). Boosts the
    // log score so the name window is chosen, but stays below matchThreshold — learned
    // aliases are what actually wake these mis-hearings.
    best = max(best, eeSkeletonScore(heard: h, target: t))
    if h == t { best = max(best, 1) }
    return best
  }

  /// Count of vowel groups (y counts as a vowel). "ozzy" and "elsie" and "kelsey" are 2.
  public static func vowelGroupCount(_ word: String) -> Int {
    let vowels = Set("aeiouy")
    var count = 0
    var inVowel = false
    for ch in WakeWordMatcher.normalize(word) {
      if vowels.contains(ch) {
        if !inVowel { count += 1; inVowel = true }
      } else {
        inVowel = false
      }
    }
    return count
  }

  public static func endsWithEESound(_ word: String) -> Bool {
    let n = WakeWordMatcher.normalize(word)
    return n.hasSuffix("y") || n.hasSuffix("i") || n.hasSuffix("ie") || n.hasSuffix("ee") || n.hasSuffix("ey")
  }

  public static func consonantSkeleton(_ word: String) -> String {
    let vowels = Set("aeiouy")
    var out: [Character] = []
    for ch in WakeWordMatcher.normalize(word) where !vowels.contains(ch) {
      if out.last != ch { out.append(ch) }
    }
    return String(out)
  }

  /// Capped below the wake threshold so "Hey Lucy" / "Hey Easy" do not auto-wake "Hey Ozzy".
  public static let eeSkeletonCap: Double = 0.62

  public static func eeSkeletonScore(heard: String, target: String) -> Double {
    let h = WakeWordMatcher.normalize(heard)
    let t = WakeWordMatcher.normalize(target)
    guard h.count >= 3, t.count >= 3 else { return 0 }
    guard endsWithEESound(h), endsWithEESound(t) else { return 0 }
    let hv = vowelGroupCount(h), tv = vowelGroupCount(t)
    guard hv == 2, tv == 2 else { return 0 }
    var score = 0.55
    let csH = consonantSkeleton(h), csT = consonantSkeleton(t)
    if !csH.isEmpty, csH == csT { score = 0.62 }
    return min(score, eeSkeletonCap)
  }

  public static func isKnownVariant(_ a: String, of b: String) -> Bool {
    let na = WakeWordMatcher.normalize(a)
    let nb = WakeWordMatcher.normalize(b)
    if na == nb { return true }
    let tailsA = Set((knownTails[nb] ?? []).map { WakeWordMatcher.normalize($0) } + [nb])
    let tailsB = Set((knownTails[na] ?? []).map { WakeWordMatcher.normalize($0) } + [na])
    // Also: if either side is listed under a known key, treat the whole family as variants of each other.
    for (key, values) in knownTails {
      let family = Set([key] + values.map { WakeWordMatcher.normalize($0) })
      if family.contains(na) && family.contains(nb) { return true }
    }
    return tailsA.contains(na) || tailsB.contains(nb)
  }

  /// Whether `transcript` starts with (or contains near the start) a hey/oye opener.
  public static func openerHeard(in transcript: String) -> Bool {
    let words = WakeWordMatcher.words(in: transcript).prefix(5).map { WakeWordMatcher.normalize($0) }
    return words.contains { isOpener($0) }
  }

  // MARK: - Internals

  private static func openers(startingWith opener: String) -> [String] {
    if opener.isEmpty { return [""] }
    if isOpener(opener) { return ["Hey", "Oye", "Ey", "Hay", "A"] }
    return [opener]
  }

  private static func join(opener: String, tail: String) -> String {
    let t = tail.trimmingCharacters(in: .whitespacesAndNewlines)
    if opener.isEmpty { return t }
    if t.isEmpty { return opener }
    return opener + " " + t
  }

  private static func tailVariants(_ tail: String) -> [String] {
    let n = WakeWordMatcher.normalize(tail)
    guard !n.isEmpty else { return [] }
    var seen = Set<String>()
    var out: [String] = []
    func add(_ s: String) {
      let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
      let k = WakeWordMatcher.normalize(t)
      guard !k.isEmpty, seen.insert(k).inserted else { return }
      out.append(t)
    }
    add(tail)
    add(n)
    if let extras = knownTails[n] {
      for e in extras { add(e) }
    }
    // Auto forms for an invented name: y/ie/i/ey, z/s, doubled letters, a leading o→au.
    if n.hasSuffix("y"), n.count >= 3 {
      let stem = String(n.dropLast())
      add(stem + "ie")
      add(stem + "i")
      add(stem + "ey")
    }
    if n.hasSuffix("ie"), n.count >= 4 {
      add(String(n.dropLast(2)) + "y")
      add(String(n.dropLast(2)) + "i")
    }
    if n.contains("zz") {
      add(n.replacingOccurrences(of: "zz", with: "ss"))
      add(n.replacingOccurrences(of: "zz", with: "z"))
    }
    if n.contains("z") {
      add(n.replacingOccurrences(of: "z", with: "s"))
    }
    if n.first == "o" {
      add("au" + n.dropFirst())
    }
    // Split the last letter ("oz e" from "oze" forms) for 4+ letter names ending in y/ie/i.
    if n.count >= 4 {
      add(String(n.dropLast()) + " " + String(n.suffix(1)))
    }
    return out
  }

  /// First letters match, or a tight sound-alike pair (s/z, c/k, f/p, o/a for Ozzy/Aussie).
  public static func firstLettersCompatible(_ a: String, _ b: String) -> Bool {
    guard let ca = a.first, let cb = b.first else { return false }
    if ca == cb { return true }
    let pair = Set([ca, cb])
    let allowed: [Set<Character>] = [
      Set(["s", "z"]),
      Set(["c", "k"]),
      Set(["f", "p"]),
      Set(["o", "a"]),
    ]
    return allowed.contains(pair)
  }

  /// Compact English phonetic key. "ozzy", "ozzie", "aussie" all collapse to the same value;
  /// "easy" and "you" do not.
  public static func phoneticKey(_ word: String) -> String {
    let s = Array(WakeWordMatcher.normalize(word))
    guard !s.isEmpty else { return "" }
    // Multi-letter substitutions on a working string.
    var t = String(s)
    let subs: [(String, String)] = [
      ("ph", "f"), ("kn", "n"), ("wr", "r"), ("igh", "i"),
      ("tch", "ch"), ("q", "k"), ("zz", "s"), ("ss", "s"),
      ("au", "o"), ("aw", "o"), ("oo", "u"),
    ]
    for (a, b) in subs { t = t.replacingOccurrences(of: a, with: b) }
    t = t.replacingOccurrences(of: "z", with: "s")
    // Trailing y/ie/ey → i
    if t.hasSuffix("ey") || t.hasSuffix("ie") { t = String(t.dropLast(2)) + "i" }
    if t.hasSuffix("y") { t = String(t.dropLast()) + "i" }
    // Drop repeated letters.
    var compact: [Character] = []
    for ch in t {
      if compact.last != ch { compact.append(ch) }
    }
    // Keep the first character; drop later vowels.
    let vowels = Set("aeiou")
    guard let first = compact.first else { return "" }
    var out = String(first)
    for ch in compact.dropFirst() where !vowels.contains(ch) {
      out.append(ch)
    }
    return out
  }
}

/// A 🔎-friendly report when the opener was heard but the custom (or configured) phrase did not fire.
public struct WakeCheck: Equatable, Sendable {
  public var transcript: String
  public var against: String
  public var bestWindow: String
  public var score: Double
  public var threshold: Double
  public var openerHeard: Bool

  public init(transcript: String, against: String, bestWindow: String, score: Double, threshold: Double, openerHeard: Bool) {
    self.transcript = transcript
    self.against = against
    self.bestWindow = bestWindow
    self.score = score
    self.threshold = threshold
    self.openerHeard = openerHeard
  }

  /// "heard “Hey ossie” — best “Hey ossie” ≈ “Hey Ozzy” 0.72 (need 0.78)"
  public var logText: String {
    let heard = transcript.isEmpty ? "(empty)" : transcript
    if bestWindow.isEmpty {
      return "heard “\(heard)” — no window near “\(against)” (need \(Self.fmt(threshold)))"
    }
    return "heard “\(heard)” — best “\(bestWindow)” ≈ “\(against)”  \(Self.fmt(score)) (need \(Self.fmt(threshold)))"
  }

  private static func fmt(_ x: Double) -> String { String(format: "%.2f", x) }
}
