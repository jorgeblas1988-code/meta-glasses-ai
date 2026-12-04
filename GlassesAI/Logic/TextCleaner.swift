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

  /// Max characters per xAI TTS request. Replies are usually much shorter; this just
  /// keeps a runaway answer from becoming one huge request.
  public static let ttsMaxChunkCharacters = 800
  /// Hard cap on spoken text. Extra content is trimmed at a sentence boundary when possible.
  public static let ttsHardCapCharacters = 4000

  /// Splits cleaned speech text into TTS-sized chunks, trimming at the hard cap first.
  public static func chunksForTTS(
    _ input: String,
    maxChunk: Int = ttsMaxChunkCharacters,
    hardCap: Int = ttsHardCapCharacters
  ) -> [String] {
    var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return [] }
    if hardCap > 0, text.count > hardCap {
      text = trimToCap(text, cap: hardCap)
    }
    guard !text.isEmpty else { return [] }
    if text.count <= maxChunk { return [text] }

    var chunks: [String] = []
    var remaining = Substring(text)
    while !remaining.isEmpty {
      if remaining.count <= maxChunk {
        let last = String(remaining).trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { chunks.append(last) }
        break
      }
      let end = remaining.index(remaining.startIndex, offsetBy: maxChunk)
      let window = remaining[..<end]
      let split = window.lastIndex(where: { ".!?".contains($0) })
        ?? window.lastIndex(where: { $0.isWhitespace })
        ?? remaining.index(before: end)
      var chunk = remaining[...split].trimmingCharacters(in: .whitespacesAndNewlines)
      var next = remaining.index(after: split)
      if chunk.isEmpty {
        chunk = remaining[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        next = end
      }
      if !chunk.isEmpty { chunks.append(String(chunk)) }
      if next >= remaining.endIndex { break }
      remaining = remaining[next...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return chunks.filter { !$0.isEmpty }
  }

  private static func trimToCap(_ text: String, cap: Int) -> String {
    let end = text.index(text.startIndex, offsetBy: cap)
    let prefix = text[..<end]
    if let last = prefix.lastIndex(where: { ".!?".contains($0) }) {
      return prefix[...last].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let last = prefix.lastIndex(where: { $0.isWhitespace }) {
      return prefix[..<last].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return String(prefix)
  }
}
