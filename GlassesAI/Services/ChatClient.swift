import Foundation

enum ChatClientError: LocalizedError {
  case missingKey(AIProvider)
  case badURL(String)
  case http(status: Int, message: String)
  case network(String)
  case busy
  case credit(String)

  var errorDescription: String? {
    switch self {
    case .missingKey(let p): return "No \(p.shortName) API key saved yet. Add it in Settings."
    case .badURL(let s): return "The API base URL looks wrong: \(s)"
    case .busy: return APIBusy.busyLine(language: "en")
    case .credit(let m):
      let t = APIBusy.stripURLs(m)
      return t.isEmpty ? APIBusy.creditLine(language: "en") : t
    case .http(let status, let message):
      let m = APIBusy.stripURLs(message)
      switch status {
      case 401, 403: return "\(m) (the API key was rejected)"
      case 404: return "\(m) (check the model name in Settings)"
      default: return "HTTP \(status): \(m)"
      }
    case .network(let m): return "Network problem: \(m)"
    }
  }
}

/// Talks to any OpenAI-compatible /chat/completions endpoint (OpenAI, xAI), and to xAI's Responses API for search.
struct ChatClient {
  var session: URLSession = .shared
  var onDiagnostic: ((String) -> Void)?

  func ask(
    config: ProviderConfig,
    systemPrompt: String,
    history: [ChatTurn],
    question: String,
    imageJPEG: Data?,
    imageDetail: String,
    timeout: TimeInterval = 60,
    allowCapacityRetry: Bool = true
  ) async throws -> String {
    try await withCapacityRetry(config: config, timeout: timeout, allowCapacityRetry: allowCapacityRetry) { model in
      let body = try ChatPayload.requestBody(
        model: model,
        systemPrompt: systemPrompt,
        history: history,
        question: question,
        imageJPEG: imageJPEG,
        imageDetail: imageDetail,
        reasoningEffort: config.reasoningEffort)
      let data = try await post(path: "/chat/completions", config: config, body: body, timeout: timeout)
      return try ChatPayload.parseAnswer(from: data)
    }
  }

  func askWithSearch(
    config: ProviderConfig,
    systemPrompt: String,
    history: [ChatTurn],
    question: String,
    imageJPEG: Data?,
    imageDetail: String,
    tools: [[String: Any]],
    timeout: TimeInterval = 60,
    maxTurns: Int? = nil,
    allowCapacityRetry: Bool = true
  ) async throws -> SearchAnswer {
    do {
      return try await withCapacityRetry(config: config, timeout: timeout, allowCapacityRetry: allowCapacityRetry) { model in
        let body = try ResponsesPayload.requestBody(
          model: model,
          systemPrompt: systemPrompt,
          history: history,
          question: question,
          imageJPEG: imageJPEG,
          imageDetail: imageDetail,
          reasoningEffort: config.reasoningEffort,
          tools: tools,
          maxTurns: maxTurns ?? SearchTools.maxTurns)
        let data = try await post(path: "/responses", config: config, body: body, timeout: timeout)
        let parsed = try ResponsesPayload.parse(data)
        return SearchAnswer(text: parsed.text, usage: parsed.usage, fellBackBecause: nil)
      }
    } catch ChatClientError.http(let status, let message) {
      if ResponsesPayload.shouldFallBackToChat(status: status, message: message) {
        let text = try await ask(
          config: config, systemPrompt: systemPrompt, history: history, question: question,
          imageJPEG: imageJPEG, imageDetail: imageDetail,
          timeout: timeout, allowCapacityRetry: allowCapacityRetry)
        return SearchAnswer(text: text, usage: SearchUsage(), fellBackBecause: "HTTP \(status): \(APIBusy.stripURLs(message).prefix(120))")
      }
      throw ChatClientError.http(status: status, message: message)
    }
  }

  // MARK: - Capacity retries

  private func withCapacityRetry<T>(
    config: ProviderConfig,
    timeout: TimeInterval,
    allowCapacityRetry: Bool = true,
    attempt: (String) async throws -> T
  ) async throws -> T {
    guard let key = config.apiKey, !key.isEmpty else { throw ChatClientError.missingKey(config.provider) }
    var lastCapacity: (Int, String)?
    let delays = allowCapacityRetry ? APIBusy.retryDelays : []
    for i in 0..<(1 + delays.count) {
      if i > 0 {
        let wait = delays[i - 1]
        onDiagnostic?("🔎 \(config.provider.shortName) is at capacity — retry \(i)/\(delays.count) in \(String(format: "%.1f", wait)) s")
        try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
      }
      do {
        return try await attempt(config.model)
      } catch let err as ChatClientError {
        if case .credit = err { throw err }
        if case .http(let status, let message) = err {
          if APIBusy.isCreditOrBilling(status: status, message: message) {
            throw ChatClientError.credit(APIBusy.stripURLs(message))
          }
          if APIBusy.isCapacity(status: status, message: message) {
            lastCapacity = (status, message)
            continue
          }
        }
        throw err
      }
    }
    if allowCapacityRetry, let fallback = APIBusy.fallbackModel(for: config.model) {
      onDiagnostic?("🔎 \(config.provider.shortName) still busy — trying \(fallback)")
      do {
        return try await attempt(fallback)
      } catch ChatClientError.http(let status, let message) {
        if APIBusy.isCreditOrBilling(status: status, message: message) {
          throw ChatClientError.credit(APIBusy.stripURLs(message))
        }
        if APIBusy.isCapacity(status: status, message: message) {
          throw ChatClientError.busy
        }
        throw ChatClientError.http(status: status, message: message)
      }
    }
    if lastCapacity != nil { throw ChatClientError.busy }
    throw ChatClientError.network("request failed")
  }

  private func post(path: String, config: ProviderConfig, body: Data, timeout: TimeInterval) async throws -> Data {
    var base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    while base.hasSuffix("/") { base.removeLast() }
    guard let url = URL(string: base + path), url.scheme?.hasPrefix("http") == true else {
      throw ChatClientError.badURL(config.baseURL)
    }
    guard let key = config.apiKey, !key.isEmpty else { throw ChatClientError.missingKey(config.provider) }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = "POST"
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = body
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
    return data
  }

  /// Streams `chat/completions` text deltas. One attempt, no capacity retry, so the first sentence can be spoken quickly.
  func askStream(
    config: ProviderConfig,
    systemPrompt: String,
    question: String,
    timeout: TimeInterval
  ) -> AsyncThrowingStream<String, Error> {
    let session = self.session
    return AsyncThrowingStream { continuation in
      let task = Task {
        do {
          guard let key = config.apiKey, !key.isEmpty else { throw ChatClientError.missingKey(config.provider) }
          let body = try ChatPayload.requestBody(
            model: config.model, systemPrompt: systemPrompt, history: [], question: question,
            imageJPEG: nil, imageDetail: "low", reasoningEffort: config.reasoningEffort, stream: true)
          var base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
          while base.hasSuffix("/") { base.removeLast() }
          guard let url = URL(string: base + "/chat/completions"), url.scheme?.hasPrefix("http") == true else {
            throw ChatClientError.badURL(config.baseURL)
          }
          var req = URLRequest(url: url, timeoutInterval: timeout)
          req.httpMethod = "POST"
          req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
          req.setValue("application/json", forHTTPHeaderField: "Content-Type")
          req.httpBody = body
          let (bytes, response) = try await session.bytes(for: req)
          guard let http = response as? HTTPURLResponse else { throw ChatClientError.network("no HTTP response") }
          guard (200..<300).contains(http.statusCode) else {
            throw ChatClientError.http(status: http.statusCode, message: "stream failed")
          }
          for try await line in bytes.lines {
            if Task.isCancelled { break }
            if ChatStream.isDone(line) { break }
            if let delta = ChatStream.delta(from: line) { continuation.yield(delta) }
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }
}

struct SearchAnswer {
  var text: String
  var usage: SearchUsage
  /// Non-nil when the tools request was refused and the plain chat path answered instead.
  var fellBackBecause: String?
}
