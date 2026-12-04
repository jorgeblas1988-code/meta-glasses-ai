import Foundation

/// English + Spanish support that can be unit-tested anywhere (pure Foundation).
/// The iOS-only pieces (SFSpeechRecognizer, NLLanguageRecognizer) live in Services/ and call into this.

// MARK: - Listening language option

public enum ListeningLanguage {
  /// Stored in UserDefaults under `localeID` when the user picks "English + Spanish".
  public static let bilingualID = "en+es"
  public static let bilingualLocales = ["en-US", "es-MX"]

  public struct Option: Equatable, Sendable {
    public let id: String
    public let label: String
  }

  public static let options: [Option] =
    [Option(id: bilingualID, label: "English + Spanish")]
    + ["en-US", "en-GB", "es-US", "es-MX", "es-ES", "fr-FR", "de-DE", "pt-BR", "it-IT"].map { Option(id: $0, label: $0) }

  public static func isBilingual(_ id: String) -> Bool { id == bilingualID }

  /// The recogniser locales to run for a stored setting.
  public static func localeIDs(for id: String) -> [String] {
    isBilingual(id) ? bilingualLocales : [id]
  }

  /// First locale — used where a single locale is needed (iPhone voice list, etc.).
  public static func primaryLocaleID(for id: String) -> String {
    localeIDs(for: id).first ?? "en-US"
  }

  /// "es-MX" -> "es", "zh-Hans" -> "zh", "en_US" -> "en".
  public static func languageCode(of localeOrLanguage: String) -> String {
    let t = localeOrLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if t.isEmpty { return "en" }
    if isBilingual(t) { return "en" }
    let head = t.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? t
    return head
  }

  public static func languageName(_ code: String) -> String {
    switch languageCode(of: code) {
    case "en": return "English"
    case "es": return "Spanish"
    case "fr": return "French"
    case "de": return "German"
    case "pt": return "Portuguese"
    case "it": return "Italian"
    default: return code
    }
  }

  /// Status-line text when one of the two recognisers could not run.
  public static func fallbackNotice(dropped: String, kept: String) -> String {
    "\(languageName(dropped)) recognizer couldn't start (iPhone limit) — listening in \(languageName(kept)) only"
  }
}

// MARK: - Transcript picking

public struct TranscriptCandidate: Equatable, Sendable {
  public var localeID: String
  public var text: String
  /// Average SFTranscriptionSegment confidence, 0...1. 0 means "unknown" (partial results often report 0).
  public var confidence: Double

  public init(localeID: String, text: String, confidence: Double = 0) {
    self.localeID = localeID
    self.text = text
    self.confidence = confidence
  }

  public var languageCode: String { ListeningLanguage.languageCode(of: localeID) }
  var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

public enum TranscriptPicker {
  /// Confidence differences smaller than this count as a tie.
  public static let confidenceTolerance = 0.005

  /// Picks one transcript out of the per-language recogniser results:
  ///  1. a candidate whose recogniser language matches the language detected in its own text
  ///     (when exactly one agrees it wins; if several agree, only those compete),
  ///  2. then the higher average segment confidence,
  ///  3. then the longer text, then the earlier candidate (stable).
  /// `detectLanguage` returns a bare language code ("en", "es") or nil — NLLanguageRecognizer on iOS.
  public static func pick(
    _ candidates: [TranscriptCandidate],
    detectLanguage: (String) -> String?
  ) -> TranscriptCandidate? {
    let usable = candidates.filter { !$0.trimmed.isEmpty }
    if usable.count <= 1 { return usable.first }

    let agreeing = usable.filter { cand in
      guard let detected = detectLanguage(cand.trimmed) else { return false }
      return ListeningLanguage.languageCode(of: detected) == cand.languageCode
    }
    if agreeing.count == 1 { return agreeing[0] }
    let pool = agreeing.isEmpty ? usable : agreeing

    var best = pool[0]
    for cand in pool.dropFirst() {
      if cand.confidence > best.confidence + confidenceTolerance {
        best = cand
      } else if abs(cand.confidence - best.confidence) <= confidenceTolerance,
                cand.trimmed.count > best.trimmed.count {
        best = cand
      }
    }
    return best
  }
}

// MARK: - Cheap language guess (fallback when NLLanguageRecognizer has no answer, and for tests)

public enum LanguageGuess {
  static let spanishWords: Set<String> = [
    "el", "la", "los", "las", "un", "una", "unos", "unas", "de", "del", "que", "qué", "y", "en", "es", "está", "esta",
    "esto", "eso", "estoy", "por", "para", "con", "no", "sí", "si", "se", "lo", "al", "como", "cómo", "más", "pero",
    "hay", "muy", "cuál", "cual", "dónde", "donde", "quién", "quien", "tengo", "tiene", "puedes", "puede", "favor",
    "hola", "gracias", "problema", "estación", "estacion", "controlador", "fuga", "roto", "rota", "agregar", "añadir",
    "listo", "terminado", "dile", "manda", "hora", "son", "mi", "tu", "su", "ya", "ahora", "aquí", "aqui", "esa", "ese",
  ]
  static let englishWords: Set<String> = [
    "the", "a", "an", "of", "is", "are", "was", "what", "what's", "whats", "this", "that", "it", "in", "on", "to", "and",
    "for", "with", "not", "yes", "do", "does", "can", "you", "please", "how", "where", "who", "which", "have", "has",
    "i", "i'm", "my", "your", "time", "now", "here", "there", "issue", "problem", "station", "controller", "leaking",
    "broken", "add", "done", "undo", "tell", "send", "hello", "thanks", "me", "be", "at", "from", "about",
  ]

  /// "en", "es", or nil when it can't tell.
  public static func detect(_ text: String) -> String? {
    let words = text.lowercased()
      .split(whereSeparator: { !($0.isLetter || $0 == "'") })
      .map(String.init)
    guard !words.isEmpty else { return nil }
    var es = words.filter { spanishWords.contains($0) }.count
    var en = words.filter { englishWords.contains($0) }.count
    // Spanish-only punctuation / letters are a strong hint.
    let t = text.lowercased()
    if t.contains("¿") || t.contains("¡") || t.contains("ñ") { es += 2 }
    // Words in both lists (e.g. "problem") count for neither; "es" the verb vs. nothing in English is fine.
    for w in words where spanishWords.contains(w) && englishWords.contains(w) { es -= 1; en -= 1 }
    if es > en { return "es" }
    if en > es { return "en" }
    return nil
  }
}

// MARK: - Reply language -> TTS / iPhone voice

public enum ReplyLanguage {
  static let grokBare: Set<String> = ["en", "bn", "zh", "fr", "de", "hi", "id", "it", "ja", "ko", "ru", "tr", "vi"]

  /// A language value xAI's TTS accepts (BCP-47 such as "en", "es-MX", or "auto").
  /// `preferredLocaleID` only decides Spanish/Portuguese regional variants.
  public static func grokCode(forLanguage language: String, preferredLocaleID: String = "") -> String {
    let lang = ListeningLanguage.languageCode(of: language)
    let pref = preferredLocaleID.lowercased().replacingOccurrences(of: "_", with: "-")
    switch lang {
    case "es": return pref == "es-es" ? "es-ES" : "es-MX"
    case "pt": return pref == "pt-pt" ? "pt-PT" : "pt-BR"
    case "ar": return "ar-EG"
    default: return grokBare.contains(lang) ? lang : "auto"
    }
  }

  /// A locale for AVSpeechSynthesisVoice(language:), e.g. "es-MX".
  public static func speechLocaleID(forLanguage language: String, preferredLocaleID: String = "") -> String {
    let lang = ListeningLanguage.languageCode(of: language)
    let pref = preferredLocaleID.replacingOccurrences(of: "_", with: "-")
    if !ListeningLanguage.isBilingual(pref), ListeningLanguage.languageCode(of: pref) == lang, pref.contains("-") {
      return pref   // the user's own regional choice, e.g. en-GB or es-ES
    }
    switch lang {
    case "en": return "en-US"
    case "es": return "es-MX"
    case "fr": return "fr-FR"
    case "de": return "de-DE"
    case "pt": return "pt-BR"
    case "it": return "it-IT"
    default: return pref.isEmpty || ListeningLanguage.isBilingual(pref) ? "en-US" : pref
    }
  }
}

// MARK: - Prompts

public enum LanguagePrompt {
  public static let directive =
    "Answer in the same language the user spoke (English or Spanish). If they spoke Spanish, reply in natural Spanish."

  /// Adds the language directive to a system prompt unless it already has one.
  public static func withDirective(_ prompt: String) -> String {
    let t = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.lowercased().contains("language the user spoke") { return t }
    return t.isEmpty ? directive : t + " " + directive
  }
}

// MARK: - Time context for the system prompt

public enum TimeContext {
  /// "Friday, Dec 4, 2026, 3:22 PM PST (America/Los_Angeles)"
  public static func description(for date: Date, timeZone: TimeZone) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = timeZone
    f.dateFormat = "EEEE, MMM d, yyyy, h:mm a zzz"
    return "\(f.string(from: date)) (\(timeZone.identifier))"
  }

  public static func directive(for date: Date, timeZone: TimeZone) -> String {
    "The user's current local date and time (from their iPhone) is \(description(for: date, timeZone: timeZone)). "
      + "Use it for any question about the time, date or day, and for time-zone conversions "
      + "(for example, the time in another city: convert from this time zone). You do have this clock; never say you can't see one."
  }

  /// Appends the directive (with a fresh clock reading) to a system prompt. Called on every request.
  public static func addingTo(_ prompt: String, date: Date = Date(), timeZone: TimeZone = .current) -> String {
    let t = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let d = directive(for: date, timeZone: timeZone)
    return t.isEmpty ? d : t + "\n" + d
  }
}
