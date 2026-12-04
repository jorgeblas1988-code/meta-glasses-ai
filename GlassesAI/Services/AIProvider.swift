import Foundation

/// The two switchable back-ends. Both speak the OpenAI "chat completions" dialect.
enum AIProvider: String, CaseIterable, Identifiable {
  case xai
  case openai

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .xai: return "Grok (xAI)"
    case .openai: return "ChatGPT (OpenAI)"
    }
  }

  var shortName: String {
    switch self {
    case .xai: return "Grok"
    case .openai: return "ChatGPT"
    }
  }

  var defaultBaseURL: String {
    switch self {
    case .xai: return "https://api.x.ai/v1"
    case .openai: return "https://api.openai.com/v1"
    }
  }

  /// Model IDs change often - these are only defaults; both are editable in Settings.
  /// xAI: https://docs.x.ai/docs/models   OpenAI: https://developers.openai.com/api/docs/models
  var defaultModel: String {
    switch self {
    case .xai: return "grok-4.7"          // text + image input
    case .openai: return "gpt-6.1-terra"  // fast, strong visual reasoning
    }
  }

  /// Optional `reasoning_effort` sent with the request. Low keeps spoken answers snappy.
  var defaultReasoningEffort: String {
    switch self {
    case .xai: return "low"
    case .openai: return ""   // blank = don't send the field
    }
  }

  var keychainAccount: String { "\(rawValue)-api-key" }

  var keyHelpURL: URL {
    switch self {
    case .xai: return URL(string: "https://console.x.ai")!
    case .openai: return URL(string: "https://platform.openai.com/api-keys")!
    }
  }

  var modelKey: String { "\(rawValue).model" }
  var baseURLKey: String { "\(rawValue).baseURL" }
  var reasoningKey: String { "\(rawValue).reasoning" }
}
