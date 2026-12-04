import NaturalLanguage

/// Thin wrapper over NLLanguageRecognizer. Returns a bare language code ("en", "es", "fr"…).
/// In English + Spanish mode the recogniser is constrained to those two languages, which makes
/// short phrases ("listo", "what time is it") far more reliable.
enum LanguageDetector {
  static func detect(_ text: String, constrainedToEnglishSpanish: Bool) -> String? {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { return nil }
    let r = NLLanguageRecognizer()
    if constrainedToEnglishSpanish { r.languageConstraints = [.english, .spanish] }
    r.processString(t)
    if let lang = r.dominantLanguage {
      let confidence = r.languageHypotheses(withMaximum: 1)[lang] ?? 0
      // Very short text can come back with a low-confidence guess; trust our word lists if they have an opinion.
      if confidence < 0.6, let guess = LanguageGuess.detect(t) { return guess }
      return ListeningLanguage.languageCode(of: lang.rawValue)
    }
    return LanguageGuess.detect(t)
  }
}
