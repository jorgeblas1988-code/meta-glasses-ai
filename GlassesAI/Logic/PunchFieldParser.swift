import Foundation

/// Pulls controller, station and a clean description out of a spoken note — either from the AI's
/// JSON reply or, when the network is down, from the raw transcript.
public enum PunchFieldParser {

  public static let systemPrompt = """
    You turn a field irrigation technician's spoken punch-list note (and an optional photo of what \
    they are looking at) into structured fields. Reply with ONLY a JSON object, no markdown, no code fences:
    {"controller":"A or null","station":"12 or null","description":"short clean description of the problem"}
    Rules:
    - controller: the irrigation controller name or code if they said one (e.g. "A", "C3", "Park Place B4"). Null if they did not name a controller in this utterance.
    - station: the station / valve number if they said one (e.g. "12", "7A"). Null if none was said.
    - description: one short sentence of the problem only. Do not repeat the words "controller" or "station" unless needed. No markdown.
    If the photo shows a relevant detail they did not mention, add it briefly to the description.
    The spoken note may be in English or Spanish ("controlador" = controller, "estación" = station). \
    ALWAYS write the description in clear, professional English, translating Spanish if needed. \
    Keep controller names, station numbers, site names and numbers exactly as spoken.
    """

  /// Parse the model output. Accepts a raw JSON object, optional ``` fences, and snake_case keys.
  public static func parseAIResponse(_ raw: String) -> PunchExtraction? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("```") {
      if let nl = s.firstIndex(of: "\n") { s = String(s[s.index(after: nl)...]) }
      if let end = s.range(of: "```", options: .backwards) { s = String(s[..<end.lowerBound]) }
      s = s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let start = s.firstIndex(of: "{"), let end = s.lastIndex(of: "}") {
      s = String(s[start...end])
    }
    guard let data = s.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    func str(_ keys: String...) -> String? {
      for k in keys {
        if let v = obj[k] as? String { return PunchItem.cleanTag(v) ?? (v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : v) }
        if let n = obj[k] as? NSNumber { return String(describing: n) }
      }
      return nil
    }
    let controller = PunchItem.cleanTag(str("controller", "controllerName", "controller_name"))
    let station = PunchItem.cleanTag(str("station", "stationNumber", "station_number", "sta"))
    let description = (str("description", "issue", "problem", "notes") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if controller == nil && station == nil && description.isEmpty { return nil }
    return PunchExtraction(controller: controller, station: station, description: description)
  }

  /// Offline / fallback parse of the spoken words.
  public static func parseTranscript(_ transcript: String) -> PunchExtraction {
    let original = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    let controller = controllerName(from: original)
    let station = stationNumber(from: original)
    var description = stripTags(from: original)
    if description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      description = (controller == nil && station == nil) ? original : ""
    }
    return PunchExtraction(controller: controller, station: station, description: description)
  }

  /// Prefer the AI extraction; fill any missing field from the transcript fallback.
  public static func merged(ai: PunchExtraction?, transcript: String) -> PunchExtraction {
    let fallback = parseTranscript(transcript)
    guard var ai else { return fallback }
    if ai.controller == nil { ai.controller = fallback.controller }
    if ai.station == nil { ai.station = fallback.station }
    if ai.description.isEmpty { ai.description = fallback.description }
    return ai
  }

  // MARK: - Tag extractors

  public static func controllerName(from text: String) -> String? {
    // "controller A", "controller C3", "controller Park Place B4" — stop at a station mention or comma-clause end.
    let pattern = #"(?i)\b(?:controllers?|controlador(?:es)?)\s+(?:is\s+|to\s+|es\s+)?([A-Za-z0-9][A-Za-z0-9 ./\-]{0,40}?)(?=\s*,|\s*;|\s+stations?\b|\s+estaci[oó]n(?:es)?\b|\s+sta(?:tion)?\.?\b|\s+and\b|\s+y\b|$)"#
    guard let match = firstGroup(pattern, in: text) else { return nil }
    return PunchItem.cleanTag(trimTrailingFillers(match))
  }

  public static func stationNumber(from text: String) -> String? {
    let pattern = #"(?i)\b(?:stations?|estaci[oó]n(?:es)?|sta\.?)\s*([0-9]+[A-Za-z]?|[0-9]+\s*-\s*[0-9]+)"#
    guard let match = firstGroup(pattern, in: text) else { return nil }
    return PunchItem.cleanTag(match.replacingOccurrences(of: " ", with: ""))
  }

  static func stripTags(from text: String) -> String {
    var s = text
    let patterns = [
      #"(?i)\b(?:controllers?|controlador(?:es)?)\s+(?:is\s+|to\s+|es\s+)?[A-Za-z0-9][A-Za-z0-9 ./\-]{0,40}?(?=\s*,|\s*;|\s+stations?\b|\s+estaci[oó]n(?:es)?\b|\s+sta(?:tion)?\.?\b|\s+and\b|\s+y\b|$)"#,
      #"(?i)\b(?:stations?|estaci[oó]n(?:es)?|sta\.?)\s*[0-9]+[A-Za-z]?([0-9-]*[0-9A-Za-z]?)"#,
    ]
    for p in patterns {
      if let re = try? NSRegularExpression(pattern: p) {
        s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
      }
    }
    s = s.replacingOccurrences(of: #"(?i)\b(switch to|change to|set|use|current)\b"#, with: " ", options: .regularExpression)
    s = s.replacingOccurrences(of: #"[,;:]+"#, with: " ", options: .regularExpression)
    s = s.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func trimTrailingFillers(_ s: String) -> String {
    var t = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    for tail in [" please", " now"] {
      if t.lowercased().hasSuffix(tail) { t = String(t.dropLast(tail.count)) }
    }
    return t.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func firstGroup(_ pattern: String, in text: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    guard let m = re.firstMatch(in: text, range: range), m.numberOfRanges >= 2,
          let r = Range(m.range(at: 1), in: text) else { return nil }
    return String(text[r])
  }
}
