import Foundation

// MARK: - Faster endpointing

public enum Endpointing {
  /// A line that already looks like a question can end on a shorter pause.
  public static let questionPause: TimeInterval = 0.40

  public static func silence(for text: String) -> TimeInterval {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return ConversationAssistTiming.utteranceSilence }
    if QuestionHeuristic.evaluate(trimmed).isQuestion || trimmed.contains("?") || trimmed.contains("¿") {
      return questionPause
    }
    return ConversationAssistTiming.utteranceSilence
  }
}

public enum RecognizerHealth {
  public static func shouldRestart(taskAge: TimeInterval, idle: TimeInterval) -> Bool {
    taskAge >= ConversationAssistTiming.recognizerRestart && idle >= 0.4
  }
}

// MARK: - Small talk

public enum SmallTalkPolicy: String, Codable, Equatable, Sendable {
  case ignore
  case brief
}

public enum SmallTalk {
  private static let phrases: Set<String> = [
    "how are you", "how are you doing", "how you doing", "how it going", "how is it going",
    "how have you been", "what up", "what is up", "you good", "what new", "how about you",
    "what about you", "que tal", "como estas", "como esta", "como te va", "que hay",
    "como andas", "you know", "verdad", "no crees",
  ]

  public static func isSmallTalk(_ text: String) -> Bool {
    let joined = AssistText.words(text).filter { !["hey", "oye", "jorge", "please", "por", "favor"].contains($0) }
      .joined(separator: " ")
    return phrases.contains(joined)
  }

  public static func briefLine(language: String) -> String {
    ListeningLanguage.languageCode(of: language) == "es" ? "Bien, gracias." : "Doing well, thanks."
  }
}

// MARK: - Follow-ups

public enum FollowUp {
  /// A short line that continues the recent conversation, such as "and the other one".
  public static func isFollowUp(_ text: String, hasContext: Bool) -> Bool {
    guard hasContext else { return false }
    let words = AssistText.words(text)
    guard (2...12).contains(words.count) else { return false }
    let joined = words.joined(separator: " ")
    if words[0] == "and" || words[0] == "also" || words[0] == "entonces" || words[0] == "y" { return true }
    if joined.hasPrefix("what about") || joined.hasPrefix("how about") { return true }
    if joined.hasPrefix("the other") || joined.hasPrefix("the same") { return true }
    if joined.hasPrefix("el otro") || joined.hasPrefix("la otra") || joined.hasPrefix("lo mismo") { return true }
    return false
  }
}

// MARK: - Reply language

public enum ReplyLanguageChoice: String, Codable, Equatable, Sendable {
  case asker
  case english

  public static func resolved(preference: ReplyLanguageChoice, asker: String) -> String {
    switch preference {
    case .english: return "en"
    case .asker: return ListeningLanguage.languageCode(of: asker) == "es" ? "es" : "en"
    }
  }
}

// MARK: - Enrollment prompts (audio is discarded)

public enum EnrollmentCue {
  /// Success needs this much voiced audio, not this much wall-clock time.
  public static let minVoiced: TimeInterval = 5
  /// Give up after this long even if the room has pauses.
  public static let maxElapsed: TimeInterval = 20

  public static func prompt(elapsed: TimeInterval) -> String {
    if elapsed < 3 { return "Say: This is Jorge. I work with irrigation and water." }
    if elapsed < 8 { return "Keep going in your normal voice." }
    return "Almost done."
  }

  public static func prompt(voiced: TimeInterval) -> String {
    if voiced < 1.5 { return "Say: This is Jorge. I work with irrigation and water." }
    if voiced < 4 { return "Keep going in your normal voice." }
    return "Almost done."
  }
}

// MARK: - Streamed sentences

public struct SentenceStream: Equatable, Sendable {
  public private(set) var buffer = ""
  public private(set) var emitted = 0
  public let maxSentences: Int

  public init(maxSentences: Int = 2) {
    self.maxSentences = max(1, maxSentences)
  }

  /// Newly completed sentences, never more than `maxSentences` in total.
  public mutating func append(_ chunk: String) -> [String] {
    guard !chunk.isEmpty, emitted < maxSentences else { return [] }
    buffer += chunk
    var ready: [String] = []
    while emitted + ready.count < maxSentences, let sentence = pop() {
      ready.append(sentence)
    }
    return ready
  }

  /// Whatever is left when the stream ends, if a sentence slot remains.
  public mutating func finish() -> String? {
    let rest = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
    buffer = ""
    guard !rest.isEmpty, emitted < maxSentences else { return nil }
    emitted += 1
    return rest
  }

  private mutating func pop() -> String? {
    let chars = Array(buffer)
    guard !chars.isEmpty else { return nil }
    var i = 0
    while i < chars.count {
      let ch = chars[i]
      let boundary = ch == "!" || ch == "?" || (ch == "." && !decimal(chars, at: i))
      if boundary {
        let sentence = String(chars[0...i]).trimmingCharacters(in: .whitespacesAndNewlines)
        let restStart = i + 1
        buffer = restStart < chars.count ? String(chars[restStart...]).trimmingCharacters(in: .whitespaces) : ""
        guard !sentence.isEmpty else { return nil }
        emitted += 1
        return sentence
      }
      i += 1
    }
    return nil
  }

  private func decimal(_ chars: [Character], at index: Int) -> Bool {
    guard chars[index] == "." else { return false }
    let prev = index > 0 && chars[index - 1].isNumber
    let next = index + 1 < chars.count && chars[index + 1].isNumber
    return prev && next
  }
}

// MARK: - SSE chat deltas

public enum ChatStream {
  public static func isDone(_ line: String) -> Bool {
    payload(line) == "[DONE]"
  }

  /// Text added by one `chat/completions` stream event. Nil for keepalives and the done marker.
  public static func delta(from line: String) -> String? {
    let body = payload(line)
    guard !body.isEmpty, body != "[DONE]", let data = body.data(using: .utf8) else { return nil }
    guard
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let choices = root["choices"] as? [[String: Any]],
      let delta = choices.first?["delta"] as? [String: Any],
      let text = delta["content"] as? String,
      !text.isEmpty
    else { return nil }
    return text
  }

  private static func payload(_ line: String) -> String {
    var text = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix("data:") {
      text = String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)
    }
    return text
  }
}

// MARK: - Timing log

public struct AssistTiming: Equatable, Sendable, Identifiable {
  public var id: UUID
  public var question: String
  public var detectMs: Int
  public var answerMs: Int
  public var speakMs: Int
  public var path: String

  public init(id: UUID = UUID(), question: String, detectMs: Int, answerMs: Int, speakMs: Int, path: String) {
    self.id = id
    self.question = question
    self.detectMs = max(0, detectMs)
    self.answerMs = max(0, answerMs)
    self.speakMs = max(0, speakMs)
    self.path = path
  }
}

public enum AssistTimings {
  public static let maxEntries = 12

  public static func appended(_ log: [AssistTiming], _ item: AssistTiming) -> [AssistTiming] {
    var next = log
    next.append(item)
    if next.count > maxEntries { next.removeFirst(next.count - maxEntries) }
    return next
  }
}

// MARK: - Text history (never audio)

public struct AssistHistoryEntry: Codable, Equatable, Sendable, Identifiable {
  public var id: UUID
  public var question: String
  public var answer: String
  public var language: String
  public var at: Date

  public init(id: UUID = UUID(), question: String, answer: String, language: String, at: Date) {
    self.id = id
    self.question = question
    self.answer = answer
    self.language = language
    self.at = at
  }
}

public enum AssistHistory {
  public static let maxEntries = 40

  public static func appended(_ items: [AssistHistoryEntry], _ item: AssistHistoryEntry) -> [AssistHistoryEntry] {
    var next = items
    next.append(item)
    if next.count > maxEntries { next.removeFirst(next.count - maxEntries) }
    return next
  }

  public static func json(_ items: [AssistHistoryEntry]) throws -> Data {
    try JSONEncoder().encode(items)
  }

  public static func load(from data: Data) throws -> [AssistHistoryEntry] {
    try JSONDecoder().decode([AssistHistoryEntry].self, from: data)
  }

  /// History JSON is question/answer text. This is true only if a payload looks like stored audio.
  public static func looksLikeAudio(_ data: Data) -> Bool {
    guard let text = String(data: data, encoding: .utf8)?.lowercased() else { return false }
    return text.contains("\"wav\"") || text.contains("\"audio\"") || text.hasPrefix("riff")
  }

  public static func loadStored(_ d: UserDefaults = .standard) -> [AssistHistoryEntry] {
    guard let data = d.data(forKey: ConversationAssistKeys.history) else { return [] }
    return (try? load(from: data)) ?? []
  }

  public static func saveStored(_ items: [AssistHistoryEntry], _ d: UserDefaults = .standard) {
    guard let data = try? json(items) else { return }
    d.set(data, forKey: ConversationAssistKeys.history)
  }
}

// MARK: - Route banner and interruptions

public enum RouteBanner {
  public static func text(glassesInputActive: Bool, glassesConnected: Bool, allowPhoneFallback: Bool) -> String? {
    if glassesConnected && !glassesInputActive {
      return "Glasses aren’t the active microphone. Replies may play on the phone until the glasses route returns."
    }
    if !glassesConnected && !allowPhoneFallback {
      return "Glasses aren’t connected. Connect them, or turn on phone mic fallback in Settings."
    }
    return nil
  }
}

public enum AudioRecovery {
  public enum Event: Equatable, Sendable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case routeChanged
    case mediaReset
  }

  public enum Action: Equatable, Sendable {
    case hold
    case resume
    case reassert
  }

  public static func action(for event: Event) -> Action {
    switch event {
    case .interruptionBegan: return .hold
    case .interruptionEnded(let shouldResume): return shouldResume ? .resume : .hold
    case .routeChanged, .mediaReset: return .reassert
    }
  }
}
