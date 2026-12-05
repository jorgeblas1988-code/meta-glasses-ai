import Foundation

/// Classifies xAI / OpenAI HTTP failures so the app can retry a "model is at capacity" error
/// without ever telling the user they're out of credit — unless the message really is about billing.
public enum APIBusy {
  /// Silent retries after a capacity / overload response, before any fallback model.
  public static let retryDelays: [TimeInterval] = [1.5, 4.0]

  public static func isCapacity(status: Int, message: String) -> Bool {
    if isCreditOrBilling(status: status, message: message) { return false }
    if status == 429 || status == 503 || status == 529 { return true }
    let m = message.lowercased()
    let hints = [
      "capacity", "high demand", "priority processing", "overloaded", "over load",
      "temporarily unavailable", "too many requests", "try again later", "server is busy",
      "model is currently", "busy right now",
    ]
    return hints.contains { m.contains($0) }
  }

  /// Only an actual billing / quota problem — never a capacity 429 that mentions "rate limit".
  public static func isCreditOrBilling(status: Int, message: String) -> Bool {
    let m = message.lowercased()
    if m.contains("capacity") || m.contains("high demand") || m.contains("overloaded")
        || m.contains("priority processing") {
      return false
    }
    let hints = [
      "insufficient_quota", "insufficient quota", "insufficient funds", "insufficient credit",
      "out of credit", "out of credits", "no credit", "no credits", "billing",
      "payment required", "payment_required", "exceeded your current quota",
      "quota exceeded", "please go to billing",
    ]
    return hints.contains { m.contains($0) }
  }

  /// A cheaper / faster Grok model to try once after the retries, if the current one isn't already a "fast" SKU.
  public static func fallbackModel(for model: String) -> String? {
    let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = m.lowercased()
    guard lower.hasPrefix("grok") else { return nil }
    if lower.contains("fast") || lower.contains("mini") { return nil }
    let candidate = "grok-4-fast"
    return candidate.lowercased() == lower ? nil : candidate
  }

  public static func busyLine(language: String?) -> String {
    ListeningLanguage.languageCode(of: language ?? "en") == "es"
      ? "Grok está ocupado en este momento, inténtalo de nuevo en un minuto."
      : "Grok is busy right now, try again in a minute."
  }

  public static func creditLine(language: String?) -> String {
    ListeningLanguage.languageCode(of: language ?? "en") == "es"
      ? "La cuenta de Grok no tiene crédito. Revisa la facturación en Settings."
      : "The Grok account is out of credit. Check billing in Settings."
  }

  /// Error bodies sometimes include a dashboard URL — never read those aloud.
  public static func stripURLs(_ message: String) -> String {
    var s = message
    s = s.replacingOccurrences(of: "https?://\\S+", with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
