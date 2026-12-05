import Foundation

/// Wake-phrase presets shown in Settings. The default is "Hey Jarvis" (a real dictionary word,
/// three distinct syllables, same pronunciation in Spanish — "Oye Jarvis" means a Spanish question).
/// "Hey JB" and its fuzzy variants stay as a backup. "Tell JB" / "Ask JB" routing is unchanged.
public enum WakePhrasePreset: String, CaseIterable, Identifiable, Sendable {
  case jarvis
  case heyJB
  case jbListen
  case custom

  public var id: String { rawValue }

  public var label: String {
    switch self {
    case .jarvis: return "Hey Jarvis"
    case .heyJB: return "Hey JB"
    case .jbListen: return "JB listen"
    case .custom: return "Custom"
    }
  }

  /// Stored wake-phrase string for this preset (empty for custom — the user types it).
  public var phrase: String {
    switch self {
    case .jarvis: return "Hey Jarvis"
    case .heyJB: return "Hey JB"
    case .jbListen: return "JB listen"
    case .custom: return ""
    }
  }

  public static let defaultPhrase = "Hey Jarvis"

  public static func of(stored phrase: String) -> WakePhrasePreset {
    let t = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
    return allCases.first { $0 != .custom && $0.phrase.compare(t, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame } ?? .custom
  }
}

/// Settings selection for the wake phrase. The chosen preset is stored separately from the
/// listening phrase so Custom stays selected even before the user types one, and so a typed
/// phrase that happens to equal a built-in name does not snap the picker off Custom.
public struct WakePhraseChoice: Equatable, Sendable {
  public var preset: WakePhrasePreset
  /// Phrase the listener uses. Empty when Custom is selected and nothing has been typed yet.
  public var phrase: String
  /// Last typed custom phrase (kept when switching to a built-in so Custom can restore it).
  public var customPhrase: String

  public var showsCustomField: Bool { preset == .custom }

  /// Listening must not start on an empty custom phrase.
  public var canStartListening: Bool {
    !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  public init(preset: WakePhrasePreset, phrase: String, customPhrase: String) {
    self.preset = preset
    self.phrase = phrase
    self.customPhrase = customPhrase
  }

  /// Resolve the current choice from stored values. When `presetRaw` is missing (upgrades from
  /// 1.1.7 and earlier), infer the preset from the stored phrase via `WakePhrasePreset.of`.
  public static func load(presetRaw: String?, phrase: String, customPhrase: String?) -> WakePhraseChoice {
    let storedCustom = customPhrase ?? ""
    if let raw = presetRaw, let preset = WakePhrasePreset(rawValue: raw) {
      if preset == .custom {
        let trimmedCustom = storedCustom.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective: String
        if !trimmedCustom.isEmpty {
          effective = storedCustom
        } else if WakePhrasePreset.of(stored: phrase) == .custom {
          // Legacy: only the phrase was stored, and it is not a built-in.
          effective = phrase
        } else {
          // Custom was just picked; do not keep silently listening for a built-in phrase.
          effective = ""
        }
        return WakePhraseChoice(preset: .custom, phrase: effective, customPhrase: effective)
      }
      return WakePhraseChoice(preset: preset, phrase: preset.phrase, customPhrase: storedCustom)
    }
    let inferred = WakePhrasePreset.of(stored: phrase)
    if inferred == .custom {
      let custom = storedCustom.isEmpty ? phrase : storedCustom
      return WakePhraseChoice(preset: .custom, phrase: custom, customPhrase: custom)
    }
    return WakePhraseChoice(preset: inferred, phrase: inferred.phrase, customPhrase: storedCustom)
  }

  /// Apply a picker selection. Picking Custom restores a previously typed custom phrase, or
  /// starts empty (never leaves a built-in phrase as the listener value).
  public func selecting(_ preset: WakePhrasePreset) -> WakePhraseChoice {
    if preset == .custom {
      let kept = customPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : customPhrase
      return WakePhraseChoice(preset: .custom, phrase: kept, customPhrase: kept)
    }
    return WakePhraseChoice(preset: preset, phrase: preset.phrase, customPhrase: customPhrase)
  }

  /// Apply text typed in the custom field. The preset stays Custom even if the text equals a built-in.
  public func updatingCustom(_ text: String) -> WakePhraseChoice {
    WakePhraseChoice(preset: .custom, phrase: text, customPhrase: text)
  }

  /// One-shot 1.1.7 migration of an empty phrase or the old default "Hey JB" to "Hey Jarvis".
  /// Never changes the phrase when the user has an explicit Custom preset.
  public static func phraseAfterJarvisMigration(
    alreadyMigrated: Bool,
    storedPresetRaw: String?,
    storedPhrase: String
  ) -> String {
    if alreadyMigrated { return storedPhrase }
    if storedPresetRaw == WakePhrasePreset.custom.rawValue { return storedPhrase }
    let current = storedPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
    if current.isEmpty || current.compare(WakePhrasePreset.heyJB.phrase, options: .caseInsensitive) == .orderedSame {
      return WakePhrasePreset.defaultPhrase
    }
    return storedPhrase
  }
}

public enum WakeOpener: String, Equatable, Sendable {
  case english
  case spanish
}

public struct WakeHit: Equatable, Sendable {
  /// Words after the wake phrase, original spelling.
  public var remainder: String
  /// How the recognizer actually spelled the wake phrase, e.g. "Hey Judy".
  public var matchedAs: String
  /// Which phrase family this counted as, e.g. "Hey Jarvis".
  public var against: String
  public var opener: WakeOpener
  /// Index in the original word list of the first remainder word (end of the wake phrase).
  public var wordIndexAfter: Int
}

public struct WakeNearMiss: Equatable, Sendable {
  public var text: String
  public var score: Double
  public var against: String
  /// "hey judy ~ Hey JB  0.82"
  public var logText: String {
    "“\(text)” ≈ “\(against)”  \(String(format: "%.2f", score))"
  }
}

/// Finds the configured wake phrase AND the built-in Jarvis / JB backups (with known mis-hearings)
/// in a live transcript. Pure Foundation so it can be unit-tested.
public enum WakeDetection {
  public static let spanishOpeners: Set<String> = ["oye", "oy", "ey", "ei"]

  /// Phrases that only count as a wake if the speaker continued (otherwise "hey travis" or "baby" are just words).
  /// "Hey Jarvis" / "Oye Jarvis" alone still wake — the user may pause before the question.
  public static let requiresQuestionCanon: Set<String> = Set(
    ["hey travis", "oye travis", "travis", "jarvis", "baby", "babe"].map { canonical($0) }
  )
  public static let startOnlyCanon: Set<String> = Set(["baby", "babe"].map { canonical($0) })

  /// Always accepted in addition to the configured phrase, so "Hey JB" still works when the default is "Hey Jarvis".
  public static let backupPhrases = ["Hey Jarvis", "Oye Jarvis", "Hey JB", "Oye JB", "JB listen"]

  /// Known STT misspellings, all matched with the regular WakeWordMatcher (accents/case folded, letter names collapsed).
  public static let aliases: [(phrase: String, against: String)] = [
    // Jarvis
    ("Hey Jarvis", "Hey Jarvis"), ("Oye Jarvis", "Hey Jarvis"), ("Ey Jarvis", "Hey Jarvis"),
    ("Hey Jervis", "Hey Jarvis"), ("Hey Jarvas", "Hey Jarvis"), ("Hey Jarviss", "Hey Jarvis"),
    ("A Jarvis", "Hey Jarvis"), ("Hay Jarvis", "Hey Jarvis"), ("Hey Jarvis", "Hey Jarvis"),
    ("Hey Travis", "Hey Jarvis"), ("Oye Travis", "Hey Jarvis"),
    ("Jarvis", "Hey Jarvis"), ("Oye Jarvis", "Hey Jarvis"),
    // JB
    ("Hey JB", "Hey JB"), ("Oye JB", "Hey JB"), ("Ey JB", "Hey JB"),
    ("Hey Jay Bee", "Hey JB"), ("Hey J B", "Hey JB"), ("Hey Jaybee", "Hey JB"),
    ("Hey GB", "Hey JB"), ("A JB", "Hey JB"), ("Hey JV", "Hey JB"),
    ("Hey Judy", "Hey JB"), ("Hey Jady", "Hey JB"), ("Hey JD", "Hey JB"),
    ("Oye Jota Be", "Hey JB"), ("Ey Jota Be", "Hey JB"), ("Hey Jota Be", "Hey JB"),
    ("Baby", "Hey JB"), ("Babe", "Hey JB"),
    // JB listen
    ("JB listen", "JB listen"), ("Jay Bee listen", "JB listen"), ("Jaybee listen", "JB listen"),
  ]

  public static func phrasesToTry(configured: String) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    func add(_ p: String) {
      let k = canonical(p)
      guard !k.isEmpty, !seen.contains(k) else { return }
      seen.insert(k)
      out.append(p)
    }
    add(configured)
    // Custom spellings are matched strictly (see customVariantHit) plus a phonetic score
    // (fuzzyCustomHit). They are not fed through WakeWordMatcher, whose joined edit
    // distance on a longer alias like "Hey Ozzie" would also accept "Hey izzi".
    for b in backupPhrases { add(b) }
    for a in aliases { add(a.phrase) }
    return out
  }

  public static func lastMatch(in transcript: String, configuredPhrase: String, learnedNames: [String] = []) -> WakeHit? {
    let raw = WakeWordMatcher.words(in: transcript)
    var best: WakeHit?
    for phrase in phrasesToTry(configured: configuredPhrase) {
      guard let m = WakeWordMatcher(phrase: phrase).lastMatch(in: transcript) else { continue }
      if requiresQuestionCanon.contains(canonical(phrase)), QuestionQuality.meaningfulWords(m.remainder).isEmpty {
        continue
      }
      // "baby" / "babe" only count at the start of the utterance (after leading filler), never mid-sentence.
      if startOnlyCanon.contains(canonical(phrase)) {
        let prefix = raw.prefix(m.wordIndexAfter).joined(separator: " ")
        let head = WakeWordMatcher.normalize(CommandNoise.strip(prefix))
        if head != canonical(phrase) { continue }
      }
      let against = aliases.first { canonical($0.phrase) == canonical(phrase) }?.against
        ?? (canonical(phrase) == canonical(configuredPhrase) || WakeVariants.score(heard: phrase, configured: configuredPhrase) >= WakeVariants.matchThreshold
            ? configuredPhrase : phrase)
      // Opener comes from the words the user actually said ("Oye Jarvis"), not from the alias we matched ("Hey Jarvis").
      let opener = opener(in: raw, wordIndexAfter: m.wordIndexAfter)
      let hit = WakeHit(
        remainder: m.remainder,
        matchedAs: rawPrefix(raw, end: m.wordIndexAfter),
        against: against,
        opener: opener,
        wordIndexAfter: m.wordIndexAfter)
      if let b = best {
        if hit.wordIndexAfter > b.wordIndexAfter || (hit.wordIndexAfter == b.wordIndexAfter && hit.matchedAs.count >= b.matchedAs.count) {
          best = hit
        }
      } else {
        best = hit
      }
    }
    if best == nil {
      best = learnedAliasHit(in: raw, configuredPhrase: configuredPhrase, learnedNames: learnedNames)
        ?? customVariantHit(in: raw, configuredPhrase: configuredPhrase, learnedNames: learnedNames)
        ?? fuzzyCustomHit(in: raw, transcript: transcript, configuredPhrase: configuredPhrase)
    }
    return best
  }

  /// High-priority exact / near-exact match of a trained name (“Elsie”, “Kelsey”) after the opener.
  public static func learnedAliasHit(in raw: [String], configuredPhrase: String, learnedNames: [String]) -> WakeHit? {
    let names = learnedNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !WakeWordMatcher.normalize($0).isEmpty }
    guard !names.isEmpty else { return nil }
    let cfg = WakeVariants.openerAndTail(configuredPhrase)
    let norm = raw.map { WakeWordMatcher.normalize($0) }
    var best: (end: Int, window: String)?
    let startLimit = min(raw.count, 8)
    for i in 0..<startLimit {
      let word = norm[i]
      if cfg.opener.isEmpty || WakeVariants.isOpener(word) {
        let tailStart = cfg.opener.isEmpty ? i : i + 1
        for span in 1...2 where tailStart + span <= raw.count {
          let heardTail = raw[tailStart..<(tailStart + span)].map { WakeWordMatcher.normalize($0) }.joined()
          if names.contains(where: { WakeAliasBank.isNearExact(heardTail, alias: $0) }) {
            let end = tailStart + span
            if best == nil || end >= best!.end { best = (end, rawPrefix(raw, end: end)) }
          }
        }
      }
      for prefix in ["hey", "oye", "hay", "ey", "a"] where word.hasPrefix(prefix) && word.count > prefix.count {
        let rest = String(word.dropFirst(prefix.count))
        if names.contains(where: { WakeAliasBank.isNearExact(rest, alias: $0) }) {
          let end = i + 1
          if best == nil || end >= best!.end { best = (end, rawPrefix(raw, end: end)) }
        }
      }
    }
    guard let hit = best else { return nil }
    return WakeHit(
      remainder: raw[hit.end...].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
      matchedAs: hit.window,
      against: configuredPhrase,
      opener: opener(in: raw, wordIndexAfter: hit.end),
      wordIndexAfter: hit.end)
  }

  /// Exact (normalized) match of a generated or known custom spelling: "hey aussie", "hey oz e", "heyozzy".
  /// Unlike `WakeWordMatcher`, this does not allow extra edit distance on the alias itself.
  public static func customVariantHit(in raw: [String], configuredPhrase: String, learnedNames: [String] = []) -> WakeHit? {
    let cfg = WakeVariants.openerAndTail(configuredPhrase)
    guard !cfg.tail.isEmpty else { return nil }
    var tails = Set<String>()
    tails.insert(cfg.tail)
    for n in learnedNames { let k = WakeWordMatcher.normalize(n); if !k.isEmpty { tails.insert(k) } }
    for v in WakeVariants.phrases(for: configuredPhrase) {
      let p = WakeVariants.openerAndTail(v)
      if !p.tail.isEmpty { tails.insert(p.tail) }
    }
    let norm = raw.map { WakeWordMatcher.normalize($0) }
    var best: (end: Int, window: String)?
    let startLimit = min(raw.count, 8)
    for i in 0..<startLimit {
      let word = norm[i]
      if cfg.opener.isEmpty || WakeVariants.isOpener(word) {
        let tailStart = cfg.opener.isEmpty ? i : i + 1
        for span in 1...3 where tailStart + span <= raw.count {
          let heardTail = raw[tailStart..<(tailStart + span)].map { WakeWordMatcher.normalize($0) }.joined()
          if tails.contains(heardTail) {
            let end = tailStart + span
            if best == nil || end >= best!.end { best = (end, rawPrefix(raw, end: end)) }
          }
        }
      }
      for prefix in ["hey", "oye", "hay", "ey", "a"] where word.hasPrefix(prefix) && word.count > prefix.count {
        let rest = String(word.dropFirst(prefix.count))
        if tails.contains(rest) {
          let end = i + 1
          if best == nil || end >= best!.end { best = (end, rawPrefix(raw, end: end)) }
        }
      }
    }
    guard let hit = best else { return nil }
    return WakeHit(
      remainder: raw[hit.end...].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
      matchedAs: hit.window,
      against: configuredPhrase,
      opener: opener(in: raw, wordIndexAfter: hit.end),
      wordIndexAfter: hit.end)
  }

  /// Phonetic / scored match of a custom phrase when none of the generated spellings hit via edit distance.
  public static func fuzzyCustomHit(in raw: [String], transcript: String, configuredPhrase: String) -> WakeHit? {
    _ = transcript
    let cfg = WakeVariants.openerAndTail(configuredPhrase)
    guard !cfg.tail.isEmpty else { return nil }
    let norm = raw.map { WakeWordMatcher.normalize($0) }
    var best: (end: Int, window: String, score: Double)?
    func consider(end: Int, score: Double) {
      guard score >= WakeVariants.matchThreshold else { return }
      if best == nil || score > best!.score || (score == best!.score && end >= best!.end) {
        best = (end, rawPrefix(raw, end: end), score)
      }
    }
    let startLimit = min(raw.count, 8)
    for i in 0..<startLimit {
      let word = norm[i]
      if cfg.opener.isEmpty || WakeVariants.isOpener(word) {
        let tailStart = cfg.opener.isEmpty ? i : i + 1
        for span in 1...3 where tailStart + span <= raw.count {
          let heardTail = raw[tailStart..<(tailStart + span)].map { WakeWordMatcher.normalize($0) }.joined()
          consider(end: tailStart + span, score: WakeVariants.tailScore(heard: heardTail, target: cfg.tail))
        }
      }
      // Merged opener+tail in one token, e.g. "heyozzy" / "heyaussie".
      for prefix in ["hey", "oye", "hay", "ey"] where word.hasPrefix(prefix) && word.count > prefix.count {
        let rest = String(word.dropFirst(prefix.count))
        consider(end: i + 1, score: WakeVariants.tailScore(heard: rest, target: cfg.tail))
      }
    }
    guard let hit = best else { return nil }
    return WakeHit(
      remainder: raw[hit.end...].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
      matchedAs: hit.window,
      against: configuredPhrase,
      opener: opener(in: raw, wordIndexAfter: hit.end),
      wordIndexAfter: hit.end)
  }

  public static func strip(_ transcript: String, configuredPhrase: String, learnedNames: [String] = []) -> String {
    lastMatch(in: transcript, configuredPhrase: configuredPhrase, learnedNames: learnedNames)?.remainder
      ?? transcript.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Best almost-match in the transcript (no full hit, or a separate early window). Used for 🔎 tuning logs.
  /// Returns nil when the score is below `minScore` or a full match already covers the same words.
  public static func nearMiss(in transcript: String, configuredPhrase: String, minScore: Double = 0.55) -> WakeNearMiss? {
    // When a custom phrase is active, never label the almost-wake as "Hey JB" / "Hey Jarvis".
    // Score the configured phrase (and its variants) first; only fall back to built-in backups
    // when the configured phrase itself is one of those built-ins.
    if let custom = bestConfiguredWindow(in: transcript, configuredPhrase: configuredPhrase),
       custom.score >= min(minScore, WakeVariants.nearMissThreshold), custom.score < 0.999 {
      if let hit = lastMatch(in: transcript, configuredPhrase: configuredPhrase) {
        if canonical(custom.window) == canonical(hit.matchedAs) { return nil }
      }
      return WakeNearMiss(text: custom.window, score: custom.score, against: configuredPhrase)
    }
    if WakePhrasePreset.of(stored: configuredPhrase) == .custom {
      return nil
    }
    let raw = WakeWordMatcher.words(in: transcript)
    guard !raw.isEmpty else { return nil }
    let targets = [configuredPhrase] + backupPhrases + aliases.map(\.against)
    var uniqueTargets: [String] = []
    var seen = Set<String>()
    for t in targets {
      let k = canonical(t)
      if seen.insert(k).inserted { uniqueTargets.append(t) }
    }
    var best: WakeNearMiss?
    let maxSpan = 4
    let startLimit = min(raw.count, 6)
    for i in 0..<startLimit {
      for span in 1...maxSpan where i + span <= raw.count {
        let window = raw[i..<(i + span)].joined(separator: " ")
        let joined = canonical(window)
        guard joined.count >= 3 else { continue }
        for target in uniqueTargets {
          let score = similarity(joined, canonical(target))
          if score >= minScore, score < 0.999 {
            if best == nil || score > best!.score {
              best = WakeNearMiss(text: window, score: score, against: target)
            }
          }
        }
      }
    }
    // If we already have a real match, only report a near-miss when it's a *different* window (helps catch "Hey Judy" before it was added as an alias).
    if let hit = lastMatch(in: transcript, configuredPhrase: configuredPhrase), let miss = best {
      if canonical(miss.text) == canonical(hit.matchedAs) || miss.score < 0.55 { return nil }
    }
    return best
  }

  /// Best window scored against the *configured* phrase (custom or built-in), never against a backup.
  public static func bestConfiguredWindow(in transcript: String, configuredPhrase: String) -> (window: String, score: Double)? {
    let raw = WakeWordMatcher.words(in: transcript)
    guard !raw.isEmpty else { return nil }
    let norm = raw.map { WakeWordMatcher.normalize($0) }
    // Always score opener + the following 1-2 words. The name dominates the score.
    // A bare "Hey" (score 0) must not win over "Hey Elsie".
    var candidates: [(window: String, score: Double, hasName: Bool)] = []
    if let i = norm.firstIndex(where: { WakeVariants.isOpener($0) }) {
      for span in 1...2 where i + 1 + span <= raw.count {
        let end = i + 1 + span
        let window = raw[i..<end].joined(separator: " ")
        candidates.append((window, WakeVariants.score(heard: window, configured: configuredPhrase), true))
      }
      if candidates.isEmpty {
        let window = raw[i]
        candidates.append((window, WakeVariants.score(heard: window, configured: configuredPhrase), false))
      }
    } else {
      let window = raw.prefix(2).joined(separator: " ")
      candidates.append((window, WakeVariants.score(heard: window, configured: configuredPhrase), false))
    }
    return candidates.max { a, b in
      if a.score != b.score { return a.score < b.score }
      if a.hasName != b.hasName { return !a.hasName && b.hasName }
      return a.window.count < b.window.count
    }.map { ($0.window, $0.score) }
  }

  /// Verbatim transcript + best custom/configured score vs the wake threshold.
  /// Logged when a hey/oye opener is heard but no wake fires.
  public static func wakeCheck(in transcript: String, configuredPhrase: String) -> WakeCheck {
    let opener = WakeVariants.openerHeard(in: transcript)
    let best = bestConfiguredWindow(in: transcript, configuredPhrase: configuredPhrase)
    return WakeCheck(
      transcript: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
      against: configuredPhrase,
      bestWindow: best?.window ?? "",
      score: best?.score ?? 0,
      threshold: WakeVariants.matchThreshold,
      openerHeard: opener)
  }

  /// en-US for bilingual wake listening (English is the primary and is never dropped). Otherwise the Settings locale.
  public static func wakeLocaleID(settingsLocaleID: String) -> String {
    ListeningLanguage.isBilingual(settingsLocaleID) ? "en-US" : ListeningLanguage.primaryLocaleID(for: settingsLocaleID)
  }

  /// After the wake phrase: "Oye Jarvis" / "Oye JB" → es-MX; "Hey Jarvis" / "Hey JB" → en-US (or the single Settings language).
  public static func questionLocaleID(settingsLocaleID: String, opener: WakeOpener) -> String {
    guard ListeningLanguage.isBilingual(settingsLocaleID) else {
      return ListeningLanguage.primaryLocaleID(for: settingsLocaleID)
    }
    return opener == .spanish ? "es-MX" : "en-US"
  }

  public static func opener(forPhrase phrase: String) -> WakeOpener {
    let first = WakeWordMatcher.words(in: phrase).first.map { WakeWordMatcher.normalize($0) } ?? ""
    return spanishOpeners.contains(first) ? .spanish : .english
  }

  public static func opener(in raw: [String], wordIndexAfter: Int) -> WakeOpener {
    let consumed = raw.prefix(min(max(0, wordIndexAfter), raw.count)).map { WakeWordMatcher.normalize($0) }
    return consumed.contains(where: { spanishOpeners.contains($0) }) ? .spanish : .english
  }

  public static func similarity(_ a: String, _ b: String) -> Double {
    if a == b { return 1 }
    let n = max(a.count, b.count)
    guard n > 0 else { return 1 }
    return 1 - Double(WakeWordMatcher.levenshtein(a, b)) / Double(n)
  }

  static func canonical(_ text: String) -> String {
    WakeWordMatcher.words(in: text).map { WakeWordMatcher.normalize($0) }.filter { !$0.isEmpty }.joined()
  }

  static func rawPrefix(_ raw: [String], end: Int) -> String {
    guard end > 0 else { return "" }
    return raw.prefix(min(end, raw.count)).joined(separator: " ")
  }
}

public enum QuestionQuality {
  /// Words that carry meaning, after leading noise is stripped. Single letters and leftover fillers are dropped.
  public static func meaningfulWords(_ text: String) -> [String] {
    let stripped = CommandNoise.strip(text)
    return WakeWordMatcher.words(in: stripped).filter { w in
      let n = WakeWordMatcher.normalize(w)
      if n.isEmpty || n.count == 1 { return false }
      if CommandNoise.noiseWords.contains(n) { return false }
      return true
    }
  }

  /// A question with fewer than two real words is too thin to send to Grok (e.g. "Baby what", "yeah").
  public static func isTooShort(_ text: String) -> Bool {
    meaningfulWords(text).count < 2
  }

  /// Keep a longer remainder when a later partial shrinks or garbles it.
  /// "what do you see" stays even if the next partial is "Baby what".
  public static func prefer(current: String, incoming: String) -> String {
    let c = current.trimmingCharacters(in: .whitespacesAndNewlines)
    let i = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
    if i.isEmpty { return c }
    if c.isEmpty { return i }
    if i.count >= c.count { return i }
    return c
  }

  public static func didntCatchLine(language: String?) -> String {
    ListeningLanguage.languageCode(of: language ?? "en") == "es"
      ? "Perdón, no te escuché bien."
      : "Sorry, I didn't catch that."
  }
}
