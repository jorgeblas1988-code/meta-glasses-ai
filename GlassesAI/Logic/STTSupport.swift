import Foundation

public struct TranscriptResult: Equatable, Sendable {
  public var text: String
  public var duration: Double
  public init(text: String, duration: Double) { self.text = text; self.duration = duration }
}

/// Parsing and cost for xAI Speech-to-Text (`POST /v1/stt`, model `grok-voice-transcribe-2.0`).
/// REST pricing is $0.10 per hour of audio — a 10-second question is about $0.0003.
public enum GrokTranscription {
  public static let model = "grok-voice-transcribe-2.0"
  public static let dollarsPerHour = 0.10
  /// Don't bother the network with a click or a truncated buffer.
  public static let minDuration: TimeInterval = 0.4
  public static let requestTimeout: TimeInterval = 8

  public static let keyterms = [
    "Jarvis", "Hey Jarvis", "Oye Jarvis", "JB", "Hey JB", "Oye JB", "jay bee",
    "punch list", "controller", "station", "Nissho", "meter", "work order",
  ]

  /// Built-in keyterms plus the user's custom wake phrase and its variants (capped for the API).
  public static func keyterms(customPhrase: String) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for term in keyterms + WakeVariants.contextualStrings(for: customPhrase) {
      let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
      out.append(t)
      if out.count >= 50 { break }
    }
    return out
  }

  public static func parse(_ data: Data) throws -> TranscriptResult {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw ChatPayloadError.malformedResponse
    }
    let text = (root["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty { throw ChatPayloadError.emptyAnswer }
    let duration = (root["duration"] as? NSNumber)?.doubleValue ?? 0
    return TranscriptResult(text: text, duration: duration)
  }

  public static func estimatedCost(duration: Double) -> Double {
    max(0, duration) / 3_600 * dollarsPerHour
  }

  /// "8.2 s, about $0.0002"
  public static func costSummary(duration: Double) -> String {
    let c = estimatedCost(duration: duration)
    let money = String(format: c < 0.01 ? "$%.4f" : "$%.2f", c)
    return String(format: "%.1f s, about %@", max(0, duration), money)
  }
}
