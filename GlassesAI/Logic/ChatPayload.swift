import Foundation

public struct ChatTurn: Codable, Equatable, Sendable {
  public var role: String   // "user" or "assistant"
  public var text: String
  public init(role: String, text: String) { self.role = role; self.text = text }
}

public enum ChatPayloadError: Error, LocalizedError, Equatable {
  case malformedResponse
  case emptyAnswer
  case refused(String)

  public var errorDescription: String? {
    switch self {
    case .malformedResponse: return "The AI service returned a response I couldn't read."
    case .emptyAnswer: return "The AI service returned an empty answer."
    case .refused(let why): return "The AI declined: \(why)"
    }
  }
}

/// Builds / parses OpenAI-compatible `POST {base}/chat/completions` JSON. Both OpenAI
/// (https://api.openai.com/v1) and xAI (https://api.x.ai/v1) accept this shape, including
/// `image_url` content parts with base64 data URLs.
public enum ChatPayload {
  public static func requestBody(
    model: String,
    systemPrompt: String,
    history: [ChatTurn],
    question: String,
    imageJPEG: Data?,
    imageDetail: String,
    reasoningEffort: String?,
    stream: Bool = false
  ) throws -> Data {
    var messages: [[String: Any]] = []
    let sys = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if !sys.isEmpty { messages.append(["role": "system", "content": sys]) }
    for turn in history { messages.append(["role": turn.role, "content": turn.text]) }

    if let jpeg = imageJPEG {
      var imageObject: [String: Any] = ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]
      let detail = imageDetail.trimmingCharacters(in: .whitespaces)
      if !detail.isEmpty { imageObject["detail"] = detail }
      let parts: [[String: Any]] = [
        ["type": "text", "text": question],
        ["type": "image_url", "image_url": imageObject],
      ]
      messages.append(["role": "user", "content": parts])
    } else {
      messages.append(["role": "user", "content": question])
    }

    var body: [String: Any] = ["model": model, "messages": messages, "stream": stream]
    if let effort = reasoningEffort?.trimmingCharacters(in: .whitespaces), !effort.isEmpty {
      body["reasoning_effort"] = effort
    }
    return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
  }

  public static func parseAnswer(from data: Data) throws -> String {
    guard
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let choices = root["choices"] as? [[String: Any]],
      let message = choices.first?["message"] as? [String: Any]
    else { throw ChatPayloadError.malformedResponse }

    if let refusal = message["refusal"] as? String, !refusal.isEmpty,
       (message["content"] as? String ?? "").isEmpty {
      throw ChatPayloadError.refused(refusal)
    }

    var text = ""
    if let s = message["content"] as? String {
      text = s
    } else if let parts = message["content"] as? [[String: Any]] {
      text = parts.compactMap { $0["text"] as? String }.joined(separator: " ")
    }
    text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty { throw ChatPayloadError.emptyAnswer }
    return text
  }

  /// Extracts `error.message` from an API error body, if present.
  public static func parseErrorMessage(from data: Data) -> String? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : String($0.prefix(300)) }
    }
    if let err = root["error"] as? [String: Any], let msg = err["message"] as? String { return msg }
    if let err = root["error"] as? String { return err }
    if let msg = root["message"] as? String { return msg }
    return nil
  }
}
