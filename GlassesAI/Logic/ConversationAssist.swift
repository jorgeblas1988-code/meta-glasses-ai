import Foundation

/// Conversation Assist — a separate always-on mode. It does not look for a wake phrase and it
/// never starts the Jarvis assistant.
///
/// Owner speech (no speaker diarization): Apple's Speech framework does not label speakers.
/// The app stores a voice profile of pitch numbers only (never audio) after Jorge speaks a few
/// seconds. An utterance whose pitch sits near that profile, or that echoes the last whisper,
/// is treated as Jorge and is not answered. Hearing his name ("Jorge") without that pitch match
/// is treated as someone else. With no profile yet, his own questions can still reach Grok,
/// and the confirmation prompt tells Grok to ignore speech that is Jorge talking rather than
/// a question aimed at him.
///
/// Audio is never written to disk. The rolling transcript below is memory only.

public enum ConversationAssistTiming {
  /// How long a transcript must sit unchanged before it is treated as one utterance.
  public static let utteranceSilence: TimeInterval = 0.85
  /// Drop the on-device recognizer after this much quiet so the CPU can rest. The mic tap stays up.
  public static let silencePauseAfter: TimeInterval = 8
  /// Speech energy must last this long before a paused recognizer starts again.
  public static let resumeSpeech: TimeInterval = 0.28
  /// Normalized RMS below this (float PCM, roughly −36 dBFS) counts as silence.
  public static let silenceRMS: Double = 0.015
  public static let confirmTimeout: TimeInterval = 1.7
  public static let answerTimeout: TimeInterval = 2.2
  public static let searchTimeout: TimeInterval = 3.2
  public static let sttTimeout: TimeInterval = 1.8
  /// Apple's recognizer task dies around a minute; restart it while idle, before that.
  public static let recognizerRestart: TimeInterval = 45
}

// MARK: - Text

public enum AssistText {
  public static func fold(_ text: String) -> String {
    let lowered = text.lowercased()
    let mapped = lowered.map { ch -> Character in
      switch ch {
      case "á", "à", "ä": return "a"
      case "é", "è", "ë": return "e"
      case "í", "ì", "ï": return "i"
      case "ó", "ò", "ö": return "o"
      case "ú", "ù", "ü": return "u"
      case "ñ": return "n"
      default: return ch
      }
    }
    return String(mapped)
  }

  public static func words(_ text: String) -> [String] {
    fold(text)
      .split { !($0.isLetter || $0 == "'") }
      .map(String.init)
      .map(normalizeToken)
      .filter { !$0.isEmpty }
  }

  public static func normalizeToken(_ word: String) -> String {
    switch word {
    case "what's", "whats": return "what"
    case "how's", "hows": return "how"
    case "where's", "wheres": return "where"
    case "who's", "whos": return "who"
    case "when's", "whens": return "when"
    case "why's", "whys": return "why"
    case "that's", "thats": return "that"
    case "it's", "its": return "it"
    default: return word
    }
  }

  /// Splits on sentence punctuation without breaking decimals such as "3.5".
  public static func clauses(_ text: String) -> [String] {
    var parts: [String] = []
    var current = ""
    let chars = Array(text)
    var i = 0
    while i < chars.count {
      let ch = chars[i]
      if ch == "?" || ch == "!" || ch == "\n" || ch == ";" {
        current.append(ch)
        let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { parts.append(t) }
        current = ""
        i += 1
        continue
      }
      if ch == "¿" || ch == "¡" {
        let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { parts.append(t) }
        current = ""
        i += 1
        continue
      }
      if ch == "." {
        let prevIsDigit = i > 0 && chars[i - 1].isNumber
        let nextIsDigit = i + 1 < chars.count && chars[i + 1].isNumber
        if prevIsDigit && nextIsDigit {
          current.append(ch)
          i += 1
          continue
        }
        current.append(ch)
        let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { parts.append(t) }
        current = ""
        i += 1
        continue
      }
      current.append(ch)
      i += 1
    }
    let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
    if !tail.isEmpty { parts.append(tail) }
    return parts.isEmpty ? [text] : parts
  }

  public static func collapsed(_ text: String) -> String {
    words(text).joined(separator: " ")
  }
}

// MARK: - Question heuristic

public struct QuestionHit: Equatable, Sendable {
  public var isQuestion: Bool
  public var language: String
  public static let none = QuestionHit(isQuestion: false, language: "")
}

/// Fast local filter. It favors recall: a statement that slips through is rejected by the Grok
/// confirmation call, but a missed question never gets that call.
public enum QuestionHeuristic {
  private static let wh: Set<String> = ["what", "when", "where", "why", "how", "which", "who", "whom", "whose"]
  private static let spanish: Set<String> = [
    "que", "como", "cuando", "donde", "adonde", "quien", "quienes",
    "cual", "cuales", "cuanto", "cuanta", "cuantos", "cuantas",
  ]
  private static let aux: Set<String> = [
    "can", "could", "would", "will", "do", "does", "did", "are", "is",
    "have", "has", "should", "may", "might", "shall",
  ]
  private static let auxTarget: Set<String> = [
    "you", "we", "i", "he", "she", "they", "there", "it", "this", "that", "jorge",
  ]
  private static let fillers: Set<String> = [
    "um", "uh", "er", "ah", "eh", "hey", "hi", "hello", "so", "well", "ok", "okay",
    "please", "oye", "hola", "bueno", "pues", "disculpa", "disculpe", "oiga", "mira",
    "este", "jorge", "like",
  ]
  private static let acknowledgements: Set<String> = [
    "yes", "yeah", "yep", "ok", "okay", "no", "nah", "thanks", "thank", "gracias",
    "si", "vale", "bueno", "right", "sure", "hello", "hola", "bye", "adios",
    "perfecto", "perfect", "great", "cool", "alright", "mm", "hmm", "uh", "um",
  ]

  public static func evaluate(_ raw: String) -> QuestionHit {
    let original = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !original.isEmpty else { return .none }
    let hasMark = original.contains("?") || original.contains("¿")
    var matched = false
    var es = 0
    var en = 0
    for clause in AssistText.clauses(original) {
      let words = dropFillers(AssistText.words(clause))
      switch kind(words) {
      case .english: matched = true; en += 1
      case .spanish: matched = true; es += 1
      case .none: break
      }
    }
    if !matched && hasMark && !acknowledgementOnly(AssistText.words(original)) {
      matched = true
      if LanguageGuess.detect(original) == "es" || original.contains("¿") || original.contains("ñ") {
        es += 1
      } else {
        en += 1
      }
    }
    guard matched else { return .none }
    let language: String
    if es > en { language = "es" }
    else if en > es { language = "en" }
    else { language = LanguageGuess.detect(original) ?? (original.contains("¿") ? "es" : "en") }
    return QuestionHit(isQuestion: true, language: language)
  }

  private enum Kind { case english, spanish, none }

  private static func kind(_ words: [String]) -> Kind {
    guard let first = words.first else { return .none }
    if wh.contains(first) { return .english }
    if spanish.contains(first) { return .spanish }
    if first == "por", words.dropFirst().first == "que" { return .spanish }
    if first == "dime" || first == "digame" || first == "puedes" || first == "podrias" || first == "podria" || first == "sabes" {
      return .spanish
    }
    if first == "me", let second = words.dropFirst().first, ["puedes", "puede", "podrias", "podria"].contains(second) {
      return .spanish
    }
    if (first == "tell" || first == "show"), words.dropFirst().first == "me" { return .english }
    if aux.contains(first), let second = words.dropFirst().first, auxTarget.contains(second) { return .english }
    return .none
  }

  private static func dropFillers(_ words: [String]) -> [String] {
    var w = words
    func dropPairs() {
      if w.count >= 2, w[0] == "excuse", w[1] == "me" { w.removeFirst(2) }
      if w.count >= 2, w[0] == "a", w[1] == "ver" { w.removeFirst(2) }
      if w.count >= 2, w[0] == "por", w[1] == "favor" { w.removeFirst(2) }
    }
    while let first = w.first, fillers.contains(first) { w.removeFirst() }
    dropPairs()
    while let first = w.first, fillers.contains(first) { w.removeFirst() }
    return w
  }

  private static func acknowledgementOnly(_ words: [String]) -> Bool {
    let content = words.filter { !fillers.contains($0) }
    guard !content.isEmpty else { return true }
    return content.allSatisfy { acknowledgements.contains($0) }
  }
}

// MARK: - Repeat

public enum RepeatCommand {
  private static let phrases: Set<String> = [
    "repeat", "repeat that", "repeat the answer", "say that again", "say it again",
    "what did you say", "come again", "one more time",
    "repite", "repite eso", "repite la respuesta", "otra vez", "de nuevo",
    "que dijiste", "dilo otra vez", "dilo de nuevo",
  ]

  public static func isRepeat(_ text: String) -> Bool {
    var words = AssistText.words(text)
    while let first = words.first, ["hey", "oye", "please", "por", "favor", "ok", "okay"].contains(first) {
      if first == "por", words.dropFirst().first == "favor" {
        words.removeFirst(2)
      } else if first == "por" {
        break
      } else {
        words.removeFirst()
      }
    }
    return phrases.contains(words.joined(separator: " "))
  }
}

// MARK: - Owner speech

public struct VoiceProfile: Equatable, Sendable {
  public var meanPitchHz: Double
  public var pitchSpreadHz: Double
  public var sampleCount: Int
  /// 0...1 from how steady the pitch was and how many voiced windows were heard. Not audio.
  public var confidence: Double

  public init(meanPitchHz: Double, pitchSpreadHz: Double, sampleCount: Int, confidence: Double? = nil) {
    self.meanPitchHz = meanPitchHz
    self.pitchSpreadHz = pitchSpreadHz
    self.sampleCount = sampleCount
    self.confidence = confidence ?? EnrollmentScore.confidence(
      meanHz: meanPitchHz, spreadHz: pitchSpreadHz, sampleCount: sampleCount)
  }
}

extension VoiceProfile: Codable {
  private enum CodingKeys: String, CodingKey {
    case meanPitchHz, pitchSpreadHz, sampleCount, confidence
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    meanPitchHz = try c.decode(Double.self, forKey: .meanPitchHz)
    pitchSpreadHz = try c.decode(Double.self, forKey: .pitchSpreadHz)
    sampleCount = try c.decode(Int.self, forKey: .sampleCount)
    if let stored = try c.decodeIfPresent(Double.self, forKey: .confidence) {
      confidence = stored
    } else {
      confidence = EnrollmentScore.confidence(meanHz: meanPitchHz, spreadHz: pitchSpreadHz, sampleCount: sampleCount)
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(meanPitchHz, forKey: .meanPitchHz)
    try c.encode(pitchSpreadHz, forKey: .pitchSpreadHz)
    try c.encode(sampleCount, forKey: .sampleCount)
    try c.encode(confidence, forKey: .confidence)
  }
}

/// Pitch-profile quality. A tight pitch over several windows scores higher. Audio is not kept.
public enum EnrollmentScore {
  public static func confidence(meanHz: Double, spreadHz: Double, sampleCount: Int) -> Double {
    guard sampleCount >= 2, meanHz > 1 else { return 0 }
    let ratio = max(0, spreadHz) / meanHz
    let stability = max(0, 1 - (ratio / 0.25))
    let count = min(1, Double(sampleCount) / 8)
    return min(1, max(0, (0.7 * stability) + (0.3 * count)))
  }
}

public enum SpeakerGuess: String, Equatable, Sendable {
  case owner, other, unknown
}

public enum OwnerSpeech {
  public static let echoOverlap = 0.72

  public static func classify(
    text: String,
    pitchHz: Double?,
    profile: VoiceProfile?,
    lastSpokenAnswer: String
  ) -> SpeakerGuess {
    if isEcho(text, of: lastSpokenAnswer) { return .owner }
    if let hz = pitchHz, let profile, profile.sampleCount >= 2, hz.isFinite {
      return pitchMatches(hz: hz, profile: profile) ? .owner : .other
    }
    if addressesWearer(text) { return .other }
    return .unknown
  }

  /// True when `hz` is within the enrolled spread, and at least 18% of the mean pitch.
  public static func pitchMatches(hz: Double, profile: VoiceProfile) -> Bool {
    guard hz.isFinite, profile.meanPitchHz > 1 else { return false }
    let tolerance = max(profile.pitchSpreadHz * 2, profile.meanPitchHz * 0.18)
    return abs(hz - profile.meanPitchHz) <= tolerance
  }

  public static func addressesWearer(_ text: String) -> Bool {
    AssistText.words(text).contains("jorge")
  }

  public static func isEcho(_ text: String, of spoken: String) -> Bool {
    let a = AssistText.words(spoken)
    let b = AssistText.words(text)
    guard a.count >= 3, b.count >= 3 else { return false }
    let sa = Set(a)
    let sb = Set(b)
    let union = sa.union(sb).count
    guard union > 0 else { return false }
    return Double(sa.intersection(sb).count) / Double(union) >= echoOverlap
  }
}

// MARK: - Pitch (enrollment). Audio samples are not stored; only the profile numbers are.

public enum PitchEstimate {
  /// Bluetooth HFP is often 8 or 16 kHz and noisy. A pure 16 kHz recording still clears the
  /// higher bar; narrowband audio is accepted with a lower autocorrelation peak.
  public static func correlationFloor(sampleRate: Double) -> Double {
    if sampleRate < 12_000 { return 0.20 }
    if sampleRate <= 16_000 { return 0.28 }
    return 0.45
  }

  /// Normalized autocorrelation. Returns nil for silence or unvoiced noise.
  public static func fundamentalHz(samples: [Float], sampleRate: Double) -> Double? {
    guard samples.count >= 512, sampleRate > 1_000 else { return nil }
    let n = min(samples.count, 4_096)
    let minHz = 70.0
    let maxHz = 320.0
    let minLag = max(1, Int(sampleRate / maxHz))
    let maxLag = min(Int(sampleRate / minHz), n / 2)
    guard maxLag > minLag else { return nil }

    var best = 0.0
    var bestLag = minLag
    var norms = [Int: Double]()
    for lag in minLag...maxLag {
      var corr = 0.0
      var e1 = 0.0
      var e2 = 0.0
      let count = n - lag
      var i = 0
      while i < count {
        let a = Double(samples[i])
        let b = Double(samples[i + lag])
        corr += a * b
        e1 += a * a
        e2 += b * b
        i += 1
      }
      let denom = (e1 * e2).squareRoot()
      let norm = denom > 1e-8 ? corr / denom : 0
      norms[lag] = norm
      if norm > best {
        best = norm
        bestLag = lag
      }
    }
    guard best >= Self.correlationFloor(sampleRate: sampleRate) else { return nil }
    // The shortest local peak near the best score is the fundamental. A looser
    // "any lag above 90%" check locks onto a side lobe (140 Hz heard as ~150).
    let threshold = best * 0.97
    var chosen = bestLag
    var lag = minLag + 1
    while lag < maxLag {
      let here = norms[lag] ?? 0
      let prev = norms[lag - 1] ?? 0
      let next = norms[lag + 1] ?? 0
      if here >= threshold && here >= prev && here >= next {
        chosen = lag
        break
      }
      lag += 1
    }
    let y1 = norms[chosen] ?? best
    let y0 = norms[chosen - 1] ?? y1
    let y2 = norms[chosen + 1] ?? y1
    let denom = y0 - 2 * y1 + y2
    var delta = 0.0
    if abs(denom) > 1e-6 {
      delta = min(0.5, max(-0.5, 0.5 * (y0 - y2) / denom))
    }
    return sampleRate / (Double(chosen) + delta)
  }

  public static func readings(samples: [Float], sampleRate: Double, windowSeconds: Double = 0.45) -> [Double] {
    let win = Int(sampleRate * windowSeconds)
    guard win >= 512 else { return [] }
    var out: [Double] = []
    var offset = 0
    while offset + win <= samples.count {
      let slice = Array(samples[offset..<(offset + win)])
      if let hz = fundamentalHz(samples: slice, sampleRate: sampleRate) { out.append(hz) }
      offset += win
    }
    return out
  }

  public static func profile(from readings: [Double]) -> VoiceProfile? {
    let voiced = readings.filter { $0 >= 70 && $0 <= 320 }
    guard voiced.count >= 2 else { return nil }
    let mean = voiced.reduce(0, +) / Double(voiced.count)
    let variance = voiced.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(voiced.count)
    let spread = variance.squareRoot()
    return VoiceProfile(meanPitchHz: mean, pitchSpreadHz: spread, sampleCount: voiced.count)
  }
}

// MARK: - Silence gate

public struct SilenceGate: Equatable, Sendable {
  public var paused: Bool
  public var silentFor: TimeInterval
  public var speechFor: TimeInterval

  public static let listening = SilenceGate(paused: false, silentFor: 0, speechFor: 0)

  public init(paused: Bool, silentFor: TimeInterval, speechFor: TimeInterval) {
    self.paused = paused
    self.silentFor = silentFor
    self.speechFor = speechFor
  }

  public func advanced(rms: Double, dt: TimeInterval) -> SilenceGate {
    var next = self
    let step = max(0, dt)
    if rms < ConversationAssistTiming.silenceRMS {
      next.speechFor = 0
      next.silentFor += step
      if !next.paused && next.silentFor >= ConversationAssistTiming.silencePauseAfter {
        next.paused = true
      }
    } else {
      next.silentFor = 0
      next.speechFor += step
      if next.paused && next.speechFor >= ConversationAssistTiming.resumeSpeech {
        next.paused = false
        next.speechFor = 0
      }
    }
    return next
  }
}

// MARK: - Rolling transcript

public struct TranscriptLine: Equatable, Sendable {
  public var speaker: String
  public var text: String
  public var at: Date

  public init(speaker: String, text: String, at: Date) {
    self.speaker = speaker
    self.text = text
    self.at = at
  }
}

/// In-memory conversation window. Callers clear it when the mode stops. Nothing here is persisted.
public struct RollingTranscript: Equatable, Sendable {
  public var maxAge: TimeInterval
  public var maxCharacters: Int
  public private(set) var lines: [TranscriptLine]

  public init(maxAge: TimeInterval = 120, maxCharacters: Int = 1_600) {
    self.maxAge = maxAge
    self.maxCharacters = maxCharacters
    self.lines = []
  }

  public mutating func add(speaker: String, text: String, now: Date) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    lines.append(TranscriptLine(speaker: speaker, text: trimmed, at: now))
    trim(now: now)
  }

  public mutating func trim(now: Date) {
    lines.removeAll { now.timeIntervalSince($0.at) > maxAge }
    while characterCount > maxCharacters, lines.count > 1 {
      lines.removeFirst()
    }
  }

  public mutating func clear() { lines.removeAll() }

  public var characterCount: Int { lines.reduce(0) { $0 + $1.text.count } }

  public func render() -> String {
    lines.map { "[\($0.speaker)] \($0.text)" }.joined(separator: "\n")
  }
}

public struct SpokenExchange: Equatable, Sendable {
  public var question: String
  public var answer: String
  public init(question: String, answer: String) {
    self.question = question
    self.answer = answer
  }
}

public enum AssistLists {
  public static func tail<T>(_ items: [T], max: Int) -> [T] {
    guard max > 0 else { return [] }
    if items.count <= max { return items }
    return Array(items.suffix(max))
  }

  public static func render(_ pairs: [SpokenExchange], limit: Int = 4) -> String {
    tail(pairs, max: limit).map { "Q: \($0.question)\nA: \($0.answer)" }.joined(separator: "\n")
  }
}

// MARK: - Locale + STT route

/// iOS runs one speech recognizer at a time. Conversation Assist starts in en-US and moves to
/// es-MX after a Spanish utterance (and back), so a mixed conversation is covered without a wake word.
public enum ConversationLocale {
  public static func next(current: String, text: String) -> String {
    if let guess = LanguageGuess.detect(text) {
      return guess == "es" ? "es-MX" : "en-US"
    }
    if text.contains("¿") || text.contains("ñ") { return "es-MX" }
    if current.hasPrefix("es") { return "es-MX" }
    if current.hasPrefix("en") { return "en-US" }
    return current.isEmpty ? "en-US" : current
  }
}

public enum TranscriptRoute {
  /// A second Grok STT pass (language omitted, so the API can auto-detect) when Apple's
  /// single recognizer is probably in the wrong language or the transcript is weak.
  public static func shouldRefine(text: String, recognizerLocale: String, confidence: Double) -> Bool {
    if confidence > 0, confidence < 0.30 { return true }
    let recognizer = ListeningLanguage.languageCode(of: recognizerLocale)
    if let guess = LanguageGuess.detect(text), guess != recognizer { return true }
    if recognizer != "es", text.contains("¿") || text.contains("ñ") { return true }
    return false
  }

  /// nil means "omit the language field" so Grok STT can auto-detect.
  public static func sttLanguage(text: String, recognizerLocale: String) -> String? {
    let recognizer = ListeningLanguage.languageCode(of: recognizerLocale)
    guard let guess = LanguageGuess.detect(text) else { return nil }
    return guess == recognizer ? guess : nil
  }
}

// MARK: - Router

public enum AssistRoute: Equatable, Sendable {
  case drop
  case contextOnly(speaker: String)
  case repeatLast
  case confirm(speaker: String, refineWithSTT: Bool)
  /// Greeting or rhetorical line. Spoken only when Settings asks for a brief reply.
  case briefReply(speaker: String, language: String, line: String)
}

public enum ConversationAssistRouter {
  public static func route(
    text: String,
    recognizerLocale: String,
    confidence: Double,
    pitchHz: Double?,
    profile: VoiceProfile?,
    lastSpokenAnswer: String,
    hasContext: Bool = false,
    smallTalk: SmallTalkPolicy = .ignore,
    speaking: Bool = false
  ) -> AssistRoute {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || speaking { return .drop }
    if RepeatCommand.isRepeat(trimmed) { return .repeatLast }
    let speaker = OwnerSpeech.classify(
      text: trimmed, pitchHz: pitchHz, profile: profile, lastSpokenAnswer: lastSpokenAnswer)
    if speaker == .owner { return .contextOnly(speaker: speaker.rawValue) }
    if SmallTalk.isSmallTalk(trimmed) {
      let guessed = QuestionHeuristic.evaluate(trimmed).language
      let language = guessed.isEmpty ? (LanguageGuess.detect(trimmed) ?? "en") : guessed
      switch smallTalk {
      case .ignore:
        return .contextOnly(speaker: speaker.rawValue)
      case .brief:
        return .briefReply(speaker: speaker.rawValue, language: language, line: SmallTalk.briefLine(language: language))
      }
    }
    var hit = QuestionHeuristic.evaluate(trimmed)
    if !hit.isQuestion, FollowUp.isFollowUp(trimmed, hasContext: hasContext) {
      let language = LanguageGuess.detect(trimmed) ?? "en"
      hit = QuestionHit(isQuestion: true, language: language)
    }
    if !hit.isQuestion { return .contextOnly(speaker: speaker.rawValue) }
    let refine = TranscriptRoute.shouldRefine(
      text: trimmed, recognizerLocale: recognizerLocale, confidence: confidence)
    return .confirm(speaker: speaker.rawValue, refineWithSTT: refine)
  }
}

// MARK: - Fresh facts

public enum FreshFacts {
  /// Conservative on purpose: attaching web search adds a round trip, so only obvious
  /// "what is true right now" questions take that path.
  public static func needed(_ text: String) -> Bool {
    let n = AssistText.fold(text)
    let needles = [
      "weather", "forecast", "news", "headline", "score", "stock price", "share price",
      "who won", "what happened", "temperature", "traffic",
      "clima", "pronostico", "noticia", "noticias", "precio", "cuesta",
      "quien gano", "resultado", "marcador", "ahora mismo",
    ]
    return needles.contains { n.contains($0) }
  }
}

// MARK: - Model choice

public enum ConversationAssistModel {
  /// Same xAI key and base URL as Settings. A fast SKU is used when the saved model is a full
  /// reasoning model, because the whisper has to finish in a couple of seconds.
  public static let fastSKU = "grok-4-fast"

  public static func model(configured: String) -> String {
    let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    if !trimmed.isEmpty, lower.contains("fast") || lower.contains("mini") { return trimmed }
    return fastSKU
  }

  public static func reasoning(configured: String) -> String {
    let effort = configured.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch effort {
    case "", "none", "minimal", "low": return effort.isEmpty ? "low" : effort
    default: return "low"
    }
  }
}

// MARK: - Prompts and answer shaping

public enum AssistDecision: Equatable, Sendable {
  case directed(language: String)
  case ignore
}

public enum ConversationAssistPrompt {
  public static let confirmationSystem = """
  You decide whether the latest line is a real question or request directed at Jorge by someone else. \
  Jorge is the person wearing the glasses. His own speech is not a question for him. \
  Statements, greetings, and questions Jorge himself is asking someone else are not. \
  A short follow-up that only makes sense with the recent conversation still counts when it is directed at Jorge. \
  Reply with exactly YES en, YES es, or NO. Nothing else.
  """

  public static func confirmationUser(utterance: String, context: String, workContext: String) -> String {
    var parts: [String] = []
    let work = workContext.trimmingCharacters(in: .whitespacesAndNewlines)
    if !work.isEmpty { parts.append("Jorge's work:\n\(work)") }
    let ctx = context.trimmingCharacters(in: .whitespacesAndNewlines)
    if !ctx.isEmpty { parts.append("Recent conversation:\n\(ctx)") }
    parts.append("Latest line:\n\(utterance)")
    return parts.joined(separator: "\n\n")
  }

  public static func parseConfirmation(_ raw: String, fallbackLanguage: String = "en") -> AssistDecision {
    let line = raw
      .split(whereSeparator: \.isNewline)
      .first
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    if line.isEmpty { return .ignore }
    let lower = line.lowercased()
    if lower.hasPrefix("no") { return .ignore }
    let yes = lower.hasPrefix("yes") || lower.hasPrefix("sí") || lower == "si" || lower.hasPrefix("si ") || lower.hasPrefix("si,")
    guard yes else { return .ignore }
    let hasES = lower.contains("spanish") || lower.contains("español")
      || lower.range(of: #"\bes\b"#, options: .regularExpression) != nil
    let hasEN = lower.contains("english")
      || lower.range(of: #"\ben\b"#, options: .regularExpression) != nil
    if hasES && !hasEN { return .directed(language: "es") }
    if hasEN && !hasES { return .directed(language: "en") }
    if hasES && hasEN {
      let esPos = lower.range(of: "spanish")?.lowerBound
        ?? lower.range(of: "español")?.lowerBound
        ?? lower.range(of: #"\bes\b"#, options: .regularExpression)?.lowerBound
      let enPos = lower.range(of: "english")?.lowerBound
        ?? lower.range(of: #"\ben\b"#, options: .regularExpression)?.lowerBound
      if let esPos, let enPos { return .directed(language: esPos > enPos ? "es" : "en") }
    }
    let fallback = ListeningLanguage.languageCode(of: fallbackLanguage)
    return .directed(language: fallback == "es" ? "es" : "en")
  }

  public static func answerSystem(workContext: String, language: String, allowSearch: Bool) -> String {
    let name = ListeningLanguage.languageCode(of: language) == "es" ? "Spanish" : "English"
    let work = workContext.trimmingCharacters(in: .whitespacesAndNewlines)
    var text = """
    You whisper a suggested reply that Jorge can say out loud. Speak as Jorge, in \(name), \
    in one or two short sentences. No preamble, no quotes, no markdown, no lists, and do not \
    mention that you are an assistant or that this is a suggestion.
    """
    if work.isEmpty {
      text += " No extra work context was provided."
    } else {
      text += " Jorge's work context: \(work). Use it when the question is about his work."
    }
    text += " If this is a follow-up, use the recent conversation. Put the first sentence first, and make it complete on its own."
    if allowSearch {
      text += " Search only when the question needs a current fact. Then still answer in one or two spoken sentences, with no URLs and no source names."
    } else {
      text += " If you are not sure of a live fact, say so in one short sentence instead of inventing it."
    }
    return text
  }

  public static func answerUser(question: String, transcript: String, recentAnswers: String) -> String {
    var parts: [String] = []
    let recent = recentAnswers.trimmingCharacters(in: .whitespacesAndNewlines)
    if !recent.isEmpty { parts.append("Earlier suggestions:\n\(recent)") }
    let ctx = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    if !ctx.isEmpty { parts.append("Recent conversation:\n\(ctx)") }
    parts.append("Question to answer:\n\(question)")
    return parts.joined(separator: "\n\n")
  }

  /// Keeps the first `max` sentences. Decimal points between digits are not sentence breaks.
  public static func limitSentences(_ text: String, max: Int = 2) -> String {
    let cleaned = TextCleaner.forSpeech(text)
    guard !cleaned.isEmpty, max > 0 else { return "" }
    var sentences: [String] = []
    var current = ""
    let chars = Array(cleaned)
    var i = 0
    while i < chars.count {
      let ch = chars[i]
      current.append(ch)
      let boundary = ch == "!" || ch == "?" || (ch == "." && !decimalDot(chars, at: i))
      if boundary {
        let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !piece.isEmpty { sentences.append(piece) }
        current = ""
        if sentences.count == max { break }
      }
      i += 1
    }
    if sentences.count < max {
      let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
      if !piece.isEmpty { sentences.append(piece) }
    }
    return sentences.joined(separator: " ")
  }

  private static func decimalDot(_ chars: [Character], at index: Int) -> Bool {
    guard chars[index] == "." else { return false }
    let prevIsDigit = index > 0 && chars[index - 1].isNumber
    let nextIsDigit = index + 1 < chars.count && chars[index + 1].isNumber
    return prevIsDigit && nextIsDigit
  }
}

// MARK: - Settings

public enum ConversationAssistKeys {
  public static let workContext = "conversationAssist.workContext"
  public static let volume = "conversationAssist.volume"
  public static let chime = "conversationAssist.chime"
  public static let consentAccepted = "conversationAssist.consentAccepted"
  public static let voiceProfile = "conversationAssist.voiceProfile"
  public static let smallTalk = "conversationAssist.smallTalk"
  public static let replyLanguage = "conversationAssist.replyLanguage"
  public static let saveHistory = "conversationAssist.saveHistory"
  public static let history = "conversationAssist.history"
}

public struct ConversationAssistSettings: Equatable, Sendable {
  public static let defaultVolume = 0.25
  public static let minVolume = 0.05
  public static let maxVolume = 0.70

  public var workContext: String
  public var volume: Double
  public var playChime: Bool
  public var consentAccepted: Bool
  public var voiceProfile: VoiceProfile?
  public var smallTalk: SmallTalkPolicy
  public var replyLanguage: ReplyLanguageChoice
  /// Text Q&A only. Off by default. Audio is never written.
  public var saveHistory: Bool

  public init(
    workContext: String = "",
    volume: Double = ConversationAssistSettings.defaultVolume,
    playChime: Bool = true,
    consentAccepted: Bool = false,
    voiceProfile: VoiceProfile? = nil,
    smallTalk: SmallTalkPolicy = .ignore,
    replyLanguage: ReplyLanguageChoice = .asker,
    saveHistory: Bool = false
  ) {
    self.workContext = workContext
    self.volume = Self.clampedVolume(volume)
    self.playChime = playChime
    self.consentAccepted = consentAccepted
    self.voiceProfile = voiceProfile
    self.smallTalk = smallTalk
    self.replyLanguage = replyLanguage
    self.saveHistory = saveHistory
  }

  public static func clampedVolume(_ value: Double) -> Double {
    let finite = value.isFinite ? value : defaultVolume
    return min(max(finite, minVolume), maxVolume)
  }

  public static func load(_ d: UserDefaults = .standard) -> ConversationAssistSettings {
    let volume: Double
    if d.object(forKey: ConversationAssistKeys.volume) == nil {
      volume = defaultVolume
    } else {
      volume = clampedVolume(d.double(forKey: ConversationAssistKeys.volume))
    }
    var profile: VoiceProfile?
    if let data = d.data(forKey: ConversationAssistKeys.voiceProfile) {
      if let decoded = try? JSONDecoder().decode(VoiceProfile.self, from: data) {
        profile = decoded
      } else if AudioStartup.isCorruptProfile(data) {
        d.removeObject(forKey: ConversationAssistKeys.voiceProfile)
      }
    }
    let chime = d.object(forKey: ConversationAssistKeys.chime) == nil ? true : d.bool(forKey: ConversationAssistKeys.chime)
    let smallTalk = SmallTalkPolicy(rawValue: d.string(forKey: ConversationAssistKeys.smallTalk) ?? "") ?? .ignore
    let reply = ReplyLanguageChoice(rawValue: d.string(forKey: ConversationAssistKeys.replyLanguage) ?? "") ?? .asker
    return ConversationAssistSettings(
      workContext: d.string(forKey: ConversationAssistKeys.workContext) ?? "",
      volume: volume,
      playChime: chime,
      consentAccepted: d.bool(forKey: ConversationAssistKeys.consentAccepted),
      voiceProfile: profile,
      smallTalk: smallTalk,
      replyLanguage: reply,
      saveHistory: d.bool(forKey: ConversationAssistKeys.saveHistory)
    )
  }

  public func save(_ d: UserDefaults = .standard) {
    d.set(workContext, forKey: ConversationAssistKeys.workContext)
    d.set(volume, forKey: ConversationAssistKeys.volume)
    d.set(playChime, forKey: ConversationAssistKeys.chime)
    d.set(consentAccepted, forKey: ConversationAssistKeys.consentAccepted)
    d.set(smallTalk.rawValue, forKey: ConversationAssistKeys.smallTalk)
    d.set(replyLanguage.rawValue, forKey: ConversationAssistKeys.replyLanguage)
    d.set(saveHistory, forKey: ConversationAssistKeys.saveHistory)
    if let voiceProfile, let data = try? JSONEncoder().encode(voiceProfile) {
      d.set(data, forKey: ConversationAssistKeys.voiceProfile)
    } else {
      d.removeObject(forKey: ConversationAssistKeys.voiceProfile)
    }
  }

  public static func clearVoiceProfile(_ d: UserDefaults = .standard) {
    d.removeObject(forKey: ConversationAssistKeys.voiceProfile)
  }
}

// MARK: - Consent copy

public enum ConversationAssistNotice {
  public static let title = "Before Conversation Assist"
  public static let body = """
  Conversation Assist listens while you talk with other people and whispers a short suggested answer when someone asks you a question. It does not use a wake word, and it does not start the Jarvis assistant.

  Audio is never saved. A short transcript stays in memory for about two minutes and is erased when you stop the mode. Session history and meeting transcripts, if you turn them on, keep only text on this phone.

  Recording or transcribing a conversation can be illegal unless everyone agrees. In California, recording a confidential conversation generally requires every party's consent (California Penal Code section 632). Other places have their own rules. Use this mode only when the people with you know and agree, or where the law allows it.
  """
}
