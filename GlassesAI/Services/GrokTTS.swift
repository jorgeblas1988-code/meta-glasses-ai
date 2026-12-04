import Foundation

enum VoiceEngine: String, CaseIterable, Identifiable {
  case grok
  case iphone

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .grok: return "Grok voice"
    case .iphone: return "iPhone voice"
    }
  }
}

enum GrokVoice: String, CaseIterable, Identifiable {
  case ara, eve, rex, sal, leo

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .ara: return "Ara (warm, friendly)"
    case .eve: return "Eve"
    case .rex: return "Rex"
    case .sal: return "Sal"
    case .leo: return "Leo"
    }
  }

  static func resolved(_ raw: String) -> GrokVoice {
    GrokVoice(rawValue: raw) ?? .ara
  }
}

/// Thin client for xAI's text-to-speech API (`POST /v1/tts`). Returns raw MP3 bytes, or nil
/// on timeout, a non-200, a network error, or cancellation — the speaker then falls back
/// to the iPhone voice.
enum GrokTTS {
  static let endpoint = URL(string: "https://api.x.ai/v1/tts")!
  static let requestTimeout: TimeInterval = 6
  static let minSpeed = 0.7
  static let maxSpeed = 1.5
  static let defaultSpeed = 1.0

  static func clampedSpeed(_ value: Double) -> Double {
    min(max(value, minSpeed), maxSpeed)
  }

  /// xAI TTS wants a BCP-47 code from its supported list ("en", "es-MX", …) or "auto" — not "en-US".
  static func language(from localeID: String) -> String {
    ReplyLanguage.grokCode(forLanguage: ListeningLanguage.languageCode(of: localeID), preferredLocaleID: localeID)
  }

  /// Language for a reply: the detected language code ("es") plus the user's regional preference.
  static func language(forReplyLanguage code: String, preferredLocaleID: String) -> String {
    ReplyLanguage.grokCode(forLanguage: code, preferredLocaleID: preferredLocaleID)
  }

  private static let session: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = requestTimeout
    c.timeoutIntervalForResource = requestTimeout
    c.waitsForConnectivity = false
    return URLSession(configuration: c)
  }()

  static func synthesize(
    text: String,
    voice: GrokVoice,
    speed: Double,
    language: String,
    apiKey: String
  ) async -> Data? {
    var req = URLRequest(url: endpoint, timeoutInterval: requestTimeout)
    req.httpMethod = "POST"
    req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let body: [String: Any] = [
      "text": text,
      "voice_id": voice.rawValue,
      "language": language,
      "speed": clampedSpeed(speed),
      "output_format": [
        "codec": "mp3",
        "sample_rate": 24000,
        "bit_rate": 128000,
      ],
    ]
    guard let encoded = try? JSONSerialization.data(withJSONObject: body) else { return nil }
    req.httpBody = encoded

    do {
      let (data, response) = try await session.data(for: req)
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
      return data.isEmpty ? nil : data
    } catch {
      return nil
    }
  }
}
