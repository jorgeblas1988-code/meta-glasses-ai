import Foundation

// MARK: - Tools + request for xAI's Responses API (server-side web_search / x_search)

/// Builds the tool list. The model decides when (and whether) to search.
public enum SearchTools {
  /// How far back X search looks. Keeps "posts fetched" (billed per post) modest.
  public static let xSearchLookbackDays = 30

  public static func tools(timeZoneID: String, countryCode: String?, now: Date = Date()) -> [[String: Any]] {
    var location: [String: Any] = ["type": "approximate", "timezone": timeZoneID]
    if let cc = countryCode, cc.count == 2 { location["country"] = cc.uppercased() }

    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd"
    let from = f.string(from: now.addingTimeInterval(-Double(xSearchLookbackDays) * 86_400))

    return [
      ["type": "web_search", "user_location": location],
      ["type": "x_search", "from_date": from],
    ]
  }

  /// Hard cap on search "rounds" per question (xAI `max_turns`).
  public static let maxTurns = 3
}

public enum SearchPrompt {
  public static let directive =
    "You can search the web and X, but only do it when the question needs current or live information "
    + "(news, weather, sports scores, prices, stocks, recent events, what people are saying on X). "
    + "Answer from your own knowledge otherwise, and use the provided clock for the time and date. "
    + "After searching, still answer in one to three short spoken sentences: no URLs, no source names, no citation numbers, no lists."

  public static func adding(to prompt: String) -> String {
    let t = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? directive : t + "\n" + directive
  }
}

public struct SearchUsage: Equatable, Sendable {
  public var webSearchCalls = 0
  public var xSearchCalls = 0
  public var xPostsFetched = 0
  public var sourcesUsed = 0
  public init(webSearchCalls: Int = 0, xSearchCalls: Int = 0, xPostsFetched: Int = 0, sourcesUsed: Int = 0) {
    self.webSearchCalls = webSearchCalls
    self.xSearchCalls = xSearchCalls
    self.xPostsFetched = xPostsFetched
    self.sourcesUsed = sourcesUsed
  }
  public var totalCalls: Int { webSearchCalls + xSearchCalls }
  public var usedSearch: Bool { totalCalls > 0 }

  /// "2 web searches, 1 X search (19 posts)" or "no search needed".
  public var summary: String {
    guard usedSearch else { return "no search needed" }
    var parts: [String] = []
    if webSearchCalls > 0 { parts.append("\(webSearchCalls) web search\(webSearchCalls == 1 ? "" : "es")") }
    if xSearchCalls > 0 {
      parts.append("\(xSearchCalls) X search\(xSearchCalls == 1 ? "" : "es")" + (xPostsFetched > 0 ? " (\(xPostsFetched) posts)" : ""))
    }
    return parts.joined(separator: ", ")
  }
}

public struct ParsedResponse: Equatable, Sendable {
  public var text: String
  public var usage: SearchUsage
}

public enum ResponsesPayload {
  public static func requestBody(
    model: String,
    systemPrompt: String,
    history: [ChatTurn],
    question: String,
    imageJPEG: Data?,
    imageDetail: String,
    reasoningEffort: String?,
    tools: [[String: Any]],
    maxTurns: Int? = SearchTools.maxTurns
  ) throws -> Data {
    var input: [[String: Any]] = []
    let sys = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if !sys.isEmpty { input.append(["role": "system", "content": sys]) }
    for turn in history { input.append(["role": turn.role, "content": turn.text]) }
    if let jpeg = imageJPEG {
      var image: [String: Any] = ["type": "input_image", "image_url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]
      let detail = imageDetail.trimmingCharacters(in: .whitespaces)
      if !detail.isEmpty { image["detail"] = detail }
      input.append(["role": "user", "content": [["type": "input_text", "text": question], image]])
    } else {
      input.append(["role": "user", "content": question])
    }
    var body: [String: Any] = [
      "model": model,
      "input": input,
      "tools": tools,
      "store": false,                              // don't keep voice questions on xAI's servers
      "include": ["no_inline_citations"],          // no [[1]](url) links in the text to be spoken
    ]
    if let maxTurns { body["max_turns"] = maxTurns }
    if let effort = reasoningEffort?.trimmingCharacters(in: .whitespaces), !effort.isEmpty {
      body["reasoning"] = ["effort": effort]
    }
    return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
  }

  /// Final assistant text (citations stripped) + how many searches ran.
  public static func parse(_ data: Data) throws -> ParsedResponse {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw ChatPayloadError.malformedResponse
    }
    var text = ""
    var webCalls = 0, xCalls = 0
    if let output = root["output"] as? [[String: Any]] {
      for item in output {
        switch item["type"] as? String {
        case "message":
          guard (item["role"] as? String ?? "assistant") == "assistant" else { continue }
          if let parts = item["content"] as? [[String: Any]] {
            for part in parts where (part["type"] as? String) == "output_text" {
              if let t = part["text"] as? String { text += (text.isEmpty ? "" : " ") + t }
            }
          } else if let s = item["content"] as? String {
            text += (text.isEmpty ? "" : " ") + s
          }
        case "web_search_call":
          webCalls += 1
        case "custom_tool_call":
          if let name = item["name"] as? String, name.hasPrefix("x_") { xCalls += 1 }
        default: break
        }
      }
    } else if root["output"] == nil {
      throw ChatPayloadError.malformedResponse
    }
    if text.isEmpty, let s = root["output_text"] as? String { text = s }

    var usage = SearchUsage()
    if let u = root["usage"] as? [String: Any] {
      if let d = u["server_side_tool_usage_details"] as? [String: Any] {
        func n(_ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }
        usage.webSearchCalls = n("web_search_calls")
        usage.xSearchCalls = n("x_search_calls")
        usage.xPostsFetched = n("x_posts_fetched")
      }
      usage.sourcesUsed = (u["num_sources_used"] as? NSNumber)?.intValue ?? 0
    }
    // Usage block missing/partial: fall back to counting the tool-call items.
    if usage.webSearchCalls == 0 { usage.webSearchCalls = webCalls }
    if usage.xSearchCalls == 0 { usage.xSearchCalls = xCalls }

    text = stripCitations(text).trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty {
      if let err = root["error"] as? [String: Any], let m = err["message"] as? String { throw ChatPayloadError.refused(m) }
      throw ChatPayloadError.emptyAnswer
    }
    return ParsedResponse(text: text, usage: usage)
  }

  /// Removes "[[1]](https://…)" / "[1](https://…)" inline citation links and bare URLs; keeps the sentence.
  public static func stripCitations(_ input: String) -> String {
    var s = input
    s = s.replacingOccurrences(of: "\\s*\\[\\[\\d+\\]\\]\\([^)]*\\)", with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: "\\s*\\[\\d+\\]\\([^)]*\\)", with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: "\\s*\\(?https?://[^\\s)]*[^\\s).,;:!?]\\)?", with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
    s = s.replacingOccurrences(of: " ([.,;!?])", with: "$1", options: .regularExpression)
    return s
  }

  /// Which HTTP errors on the tools request mean "retry without tools" (not a key problem, not a network problem).
  public static func shouldFallBackToChat(status: Int, message: String) -> Bool {
    if APIKeyProblem.isKeyRejection(status: status, message: message) { return false }
    return [400, 404, 410, 415, 422].contains(status)
  }
}

// MARK: - Daily cost cap

/// Local safety net on top of `max_turns`: stops sending search tools once today's usage hits the cap.
/// Worst case per day ≈ 50 calls × $0.005 (web) plus 200 X posts × $0.005 ≈ $1.25.
public struct SearchBudget: Codable, Equatable, Sendable {
  public static let maxCallsPerDay = 50
  public static let maxXPostsPerDay = 200

  public var day: String
  public var calls: Int
  public var xPosts: Int

  public init(day: String, calls: Int = 0, xPosts: Int = 0) { self.day = day; self.calls = calls; self.xPosts = xPosts }

  public static func dayKey(_ date: Date = Date(), timeZone: TimeZone = .current) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = timeZone
    f.dateFormat = "yyyy-MM-dd"
    return f.string(from: date)
  }

  /// Counts reset on a new day.
  public func rolled(to key: String) -> SearchBudget { day == key ? self : SearchBudget(day: key) }

  public func allowsSearch(on key: String) -> Bool {
    let b = rolled(to: key)
    return b.calls < Self.maxCallsPerDay && b.xPosts < Self.maxXPostsPerDay
  }

  public func recording(_ usage: SearchUsage, on key: String) -> SearchBudget {
    var b = rolled(to: key)
    b.calls += usage.totalCalls
    b.xPosts += usage.xPostsFetched
    return b
  }
}
