import Foundation

enum ChatClientError: LocalizedError {
  case missingKey(AIProvider)
  case badURL(String)
  case http(status: Int, message: String)
  case network(String)

  var errorDescription: String? {
    switch self {
    case .missingKey(let p): return "No \(p.shortName) API key saved yet. Add it in Settings."
    case .badURL(let s): return "The API base URL looks wrong: \(s)"
    case .http(let status, let message):
      switch status {
      case 401, 403: return "\(message) (the API key was rejected)"
      case 404: return "\(message) (check the model name in Settings)"
      case 429: return "\(message) (rate limit or no credit on the account)"
      default: return "HTTP \(status): \(message)"
      }
    case .network(let m): return "Network problem: \(m)"
    }
  }
}

/// Talks to any OpenAI-compatible /chat/completions endpoint (OpenAI, xAI).
struct ChatClient {
  var session: URLSession = .shared

  func ask(
    config: ProviderConfig,
    systemPrompt: String,
    history: [ChatTurn],
    question: String,
    imageJPEG: Data?,
    imageDetail: String
  ) async throws -> String {
    guard let key = config.apiKey, !key.isEmpty else { throw ChatClientError.missingKey(config.provider) }

    var base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    while base.hasSuffix("/") { base.removeLast() }
    guard let url = URL(string: base + "/chat/completions"), url.scheme?.hasPrefix("http") == true else {
      throw ChatClientError.badURL(config.baseURL)
    }

    var req = URLRequest(url: url, timeoutInterval: 60)
    req.httpMethod = "POST"
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try ChatPayload.requestBody(
      model: config.model,
      systemPrompt: systemPrompt,
      history: history,
      question: question,
      imageJPEG: imageJPEG,
      imageDetail: imageDetail,
      reasoningEffort: config.reasoningEffort
    )

    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await session.data(for: req)
    } catch {
      throw ChatClientError.network(error.localizedDescription)
    }
    guard let http = response as? HTTPURLResponse else { throw ChatClientError.network("no HTTP response") }
    guard (200..<300).contains(http.statusCode) else {
      throw ChatClientError.http(status: http.statusCode,
                                 message: ChatPayload.parseErrorMessage(from: data) ?? "request failed")
    }
    return try ChatPayload.parseAnswer(from: data)
  }
}
