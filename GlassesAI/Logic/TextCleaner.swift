import Foundation

public enum TextCleaner {
  /// Strips markdown so text-to-speech doesn't read out asterisks, hashes and URLs.
  public static func forSpeech(_ input: String) -> String {
    var s = input
    s = s.replacingOccurrences(of: "```[\\s\\S]*?```", with: " ", options: .regularExpression)
    s = s.replacingOccurrences(of: "!?\\[([^\\]]*)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
    s = s.replacingOccurrences(of: "https?://\\S+", with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: "(?m)^\\s{0,3}#{1,6}\\s*", with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: "(?m)^\\s*[-*•]\\s+", with: "", options: .regularExpression)
    for ch in ["**", "__", "*", "_", "`", "~~", ">"] { s = s.replacingOccurrences(of: ch, with: "") }
    s = s.replacingOccurrences(of: "\\s*\\n+\\s*", with: ". ", options: .regularExpression)
    s = s.replacingOccurrences(of: "\\.{2,}", with: ".", options: .regularExpression)
    s = s.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
