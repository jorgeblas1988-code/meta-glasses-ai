import Foundation

/// Thin client for xAI Speech-to-Text (`POST /v1/stt`, `grok-voice-transcribe-2.0`).
/// REST is $0.10 per hour of audio — a typical 8-second question is about $0.0002.
enum GrokSTT {
  static func transcribe(
    wav: Data,
    language: String?,
    apiKey: String,
    timeout: TimeInterval = GrokTranscription.requestTimeout,
    extraKeyterms: [String] = []
  ) async -> TranscriptResult? {
    let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty, !wav.isEmpty else { return nil }
    guard let url = URL(string: "https://api.x.ai/v1/stt") else { return nil }

    let boundary = "Boundary-\(UUID().uuidString)"
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = "POST"
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    req.httpBody = multipartBody(wav: wav, language: language, boundary: boundary, extraKeyterms: extraKeyterms)

    do {
      let (data, response) = try await URLSession.shared.data(for: req)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      guard (200..<300).contains(status) else { return nil }
      return try GrokTranscription.parse(data)
    } catch {
      return nil
    }
  }

  /// `file` must be the last multipart field, per xAI's docs.
  private static func multipartBody(wav: Data, language: String?, boundary: String, extraKeyterms: [String] = []) -> Data {
    var d = Data()
    func field(_ name: String, _ value: String) {
      d.append("--\(boundary)\r\n".data(using: .utf8)!)
      d.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
      d.append("\(value)\r\n".data(using: .utf8)!)
    }
    field("model", GrokTranscription.model)
    field("format", "true")
    let lang = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !lang.isEmpty { field("language", ListeningLanguage.languageCode(of: lang)) }
    var terms: [String] = []
    var seen = Set<String>()
    for term in GrokTranscription.keyterms + extraKeyterms {
      let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
      terms.append(t)
      if terms.count >= 50 { break }
    }
    for term in terms { field("keyterm", term) }
    d.append("--\(boundary)\r\n".data(using: .utf8)!)
    d.append("Content-Disposition: form-data; name=\"file\"; filename=\"question.wav\"\r\n".data(using: .utf8)!)
    d.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
    d.append(wav)
    d.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
    return d
  }
}
