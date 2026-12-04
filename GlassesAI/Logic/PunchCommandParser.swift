import Foundation

/// Classification of one spoken utterance in (or into) Punch List mode.
public enum PunchVoiceCommand: Equatable, Sendable {
  case start(title: String?)
  case stop
  case done
  case undoLast
  case setSite(String)
  case setController(String)
  case item(String)
}

public enum PunchCommandParser {

  public static let startPhrases = [
    "start punch list",
    "start a punch list",
    "start the punch list",
    "start punchlist",
    "begin punch list",
    "begin a punch list",
    "begin the punch list",
    "open punch list",
  ]

  public static let stopPhrases = [
    "stop punch list",
    "stop the punch list",
    "stop punchlist",
    "end punch list",
    "end the punch list",
    "end punchlist",
    "finish punch list",
    "close punch list",
    "that's all",
    "thats all",
    "that is all",
  ]

  public static let donePhrases = [
    "done",
    "i'm done",
    "im done",
    "i am done",
    "that's done",
    "thats done",
    "we're done",
    "we are done",
    "send to jb",
    "send it to jb",
    "send punch list",
    "send the punch list",
    "send it",
    "done send",
  ]

  public static let undoPhrases = [
    "undo",
    "undo last",
    "undo that",
    "undo the last one",
    "undo last item",
    "delete last",
    "delete the last one",
    "delete last item",
    "remove last",
    "remove the last one",
    "remove last item",
    "scratch that",
    "forget the last one",
    "forget last",
  ]

  /// Phrases the wake-word listener should also treat as a trigger (no "hey glasses" required).
  public static var listenPhrases: [String] { startPhrases }

  public static func classify(_ utterance: String) -> PunchVoiceCommand {
    let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
    let core = stripLeadingFillers(trimmed)
    let folded = normalize(core)

    if let rest = suffix(of: folded, afterAny: startPhrases.map(normalize)) {
      let title = PunchItem.cleanTag(rest)
      return .start(title: title)
    }
    if matchesWhole(folded, anyOf: stopPhrases) { return .stop }
    if matchesWhole(folded, anyOf: donePhrases) { return .done }
    if matchesWhole(folded, anyOf: undoPhrases) { return .undoLast }
    if let site = siteName(in: core, folded: folded) { return .setSite(site) }
    if let name = controllerOnlyName(in: core, folded: folded) { return .setController(name) }
    return .item(core.isEmpty ? trimmed : core)
  }

  /// True if `transcript` contains a start-punch-list phrase (used while still in wake-word mode).
  public static func containsStartPhrase(_ transcript: String) -> Bool {
    let folded = normalize(stripLeadingFillers(transcript))
    return startPhrases.map(normalize).contains { folded == $0 || folded.hasPrefix($0 + " ") || folded.contains(" " + $0) }
  }

  // MARK: - Internals

  static func stripLeadingFillers(_ text: String) -> String {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let fillers = [
      "hey glasses", "ok glasses", "okay glasses",
      "add an issue", "add a issue", "add issue", "add a note", "add note", "add an item", "add a item", "add item",
      "new issue", "new item", "log issue", "log a note",
      "ok", "okay", "please", "alright", "all right",
    ]
    var changed = true
    while changed {
      changed = false
      let lower = s.lowercased()
      for f in fillers {
        if lower.hasPrefix(f + " ") || lower.hasPrefix(f + ",") {
          s = String(s.dropFirst(f.count)).trimmingCharacters(in: .whitespacesAndNewlines)
          if s.hasPrefix(",") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
          changed = true
          break
        }
        if lower == f { return "" }
      }
    }
    return s
  }

  static func normalize(_ text: String) -> String {
    let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
    let scalars = folded.unicodeScalars.map { CharacterSet.alphanumerics.union(.whitespaces).contains($0) ? Character($0) : " " }
    let collapsed = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return collapsed.lowercased()
  }

  static func matchesWhole(_ folded: String, anyOf phrases: [String]) -> Bool {
    phrases.map(normalize).contains(folded)
  }

  static func suffix(of folded: String, afterAny phrases: [String]) -> String? {
    for p in phrases.sorted(by: { $0.count > $1.count }) {
      if folded == p { return "" }
      if folded.hasPrefix(p + " ") { return String(folded.dropFirst(p.count + 1)) }
    }
    return nil
  }

  /// "site Costco Murrieta" / "set property Park Place".
  static func siteName(in original: String, folded: String) -> String? {
    let prefixes = [
      "set the site to ", "set site to ", "set the property to ", "set property to ",
      "this site is ", "the site is ", "site is ", "property is ",
      "set the site ", "set site ", "set the property ", "set property ",
      "site name ", "property name ",
      "property ", "site ",
    ]
    for p in prefixes {
      if folded == p.trimmingCharacters(in: .whitespaces) { return nil }
      if folded.hasPrefix(p) {
        let foldedName = String(folded.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
        guard let cleaned = PunchItem.cleanTag(foldedName) else { return nil }
        let orig = original.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = orig.range(of: foldedName, options: [.caseInsensitive, .diacriticInsensitive]) {
          return PunchItem.cleanTag(String(orig[range.lowerBound...])) ?? cleaned
        }
        return cleaned
      }
    }
    return nil
  }

  /// "controller B" / "switch to controller A" with no station and no leftover problem description.
  static func controllerOnlyName(in original: String, folded: String) -> String? {
    if folded.contains("station") || folded.contains(" sta ") || folded.hasSuffix(" sta") { return nil }
    let prefixes = [
      "switch to controller ", "change to controller ", "set controller ", "use controller ",
      "current controller ", "controller is ", "controllers ", "controller ",
    ]
    for p in prefixes {
      if folded == p.trimmingCharacters(in: .whitespaces) { return nil }
      if folded.hasPrefix(p) {
        let name = String(folded.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
        guard PunchItem.cleanTag(name) != nil else { return nil }
        // Leftover must look like a name, not a problem ("controller A is leaking").
        if name.split(separator: " ").count > 6 { return nil }
        let leftoverHasIssue = ["leak", "broke", "broken", "flood", "clog", "damage", "issue", "problem", "not working", "is down"]
          .contains { folded.contains($0) }
        if leftoverHasIssue { return nil }
        // Preserve the speaker's capitalization from the original when possible.
        return PunchFieldParser.controllerName(from: original) ?? PunchItem.cleanTag(name)
      }
    }
    return nil
  }
}
