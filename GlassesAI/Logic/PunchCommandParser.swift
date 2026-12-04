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
  ] + generatedStartPhrases

  /// English: start/begin/open + (a|the|my|new) punch list. Spanish: iniciar/empezar/comenzar + (la|una)? lista (de pendientes) / punch list.
  static let generatedStartPhrases: [String] = {
    let enVerbs = ["start", "begin", "open"]
    let enObjects = ["punch list", "a punch list", "the punch list", "my punch list", "a new punch list", "new punch list", "punchlist"]
    let esVerbs = ["iniciar", "inicia", "empezar", "empieza", "comenzar", "comienza"]
    let esObjects = [
      "lista", "la lista", "una lista", "nueva lista", "una nueva lista",
      "lista de pendientes", "la lista de pendientes", "una lista de pendientes",
      "punch list", "el punch list", "un punch list", "la punch list", "una punch list",
    ]
    var out: [String] = []
    for v in enVerbs { for o in enObjects { out.append("\(v) \(o)") } }
    for v in esVerbs { for o in esObjects { out.append("\(v) \(o)") } }
    return out
  }()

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
    // Spanish. "cancelar" ends the punch list; items already saved are kept (nothing is deleted).
    "cancelar", "cancelar lista", "cancelar punch list", "cancelar la lista",
    "detener punch list", "detener lista de pendientes", "parar punch list",
    "eso es todo", "es todo",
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
    // Spanish
    "listo", "ya esta listo", "estoy listo", "terminado", "ya termine", "he terminado", "ya acabe",
    "enviar a jb", "enviar lista", "enviar la lista", "enviar punch list",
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
    // Spanish
    "deshacer", "deshacer ultimo", "deshacer el ultimo", "deshacer eso",
    "borrar el ultimo", "borra el ultimo", "borrar ultimo", "eliminar el ultimo", "quitar el ultimo",
  ]

  /// Phrases the wake-word listener should also treat as a trigger (no "hey glasses" required).
  public static var listenPhrases: [String] { startPhrases }

  public static func classify(_ utterance: String) -> PunchVoiceCommand {
    let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
    let core = stripLeadingFillers(trimmed)
    // Commands also survive a stray leading word ("a start the punch list", "uh listo", "hey JB done").
    // The item text below keeps the original words.
    let cmd = stripLeadingFillers(CommandNoise.strip(trimmed))
    let cmdFolded = normalize(cmd)
    let folded = normalize(core)

    for (text, f) in [(cmd, cmdFolded), (core, folded)] where !f.isEmpty {
      if let rest = suffix(of: f, afterAny: startPhrases.map(normalize)) {
        return .start(title: PunchItem.cleanTag(rest))
      }
      if matchesWhole(f, anyOf: stopPhrases) { return .stop }
      if matchesWhole(f, anyOf: donePhrases) { return .done }
      if matchesWhole(f, anyOf: undoPhrases) { return .undoLast }
      if text == cmd, text != core {
        // Site / controller commands only after noise was actually stripped from the front.
        if let site = siteName(in: text, folded: f) { return .setSite(site) }
        if let name = controllerOnlyName(in: text, folded: f) { return .setController(name) }
      }
    }
    if let site = siteName(in: core, folded: folded) { return .setSite(site) }
    if let name = controllerOnlyName(in: core, folded: folded) { return .setController(name) }
    return .item(core.isEmpty ? trimmed : core)
  }

  /// True if `transcript` contains a start-punch-list phrase (used while still in wake-word mode).
  public static func containsStartPhrase(_ transcript: String) -> Bool {
    let phrases = startPhrases.map(normalize)
    for t in [stripLeadingFillers(CommandNoise.strip(transcript)), stripLeadingFillers(transcript)] {
      let folded = normalize(t)
      if phrases.contains(where: { folded == $0 || folded.hasPrefix($0 + " ") || folded.contains(" " + $0) }) { return true }
    }
    return false
  }

  // MARK: - Internals

  static func stripLeadingFillers(_ text: String) -> String {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let fillers = [
      "hey glasses", "ok glasses", "okay glasses",
      "add an issue", "add a issue", "add issue", "add a note", "add note", "add an item", "add a item", "add item",
      "new issue", "new item", "log issue", "log a note",
      "agregar un problema", "agregar problema", "agrega un problema", "agrega problema",
      "anadir un problema", "anadir problema", "anade un problema", "anade problema", "nuevo problema",
      "agregar una nota", "agregar nota",
      "ok", "okay", "please", "alright", "all right", "por favor",
    ]
    var changed = true
    while changed {
      changed = false
      let lower = foldKeepingLength(s)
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

  /// Lower-cases and strips diacritics without using any locale ("Añadir" -> "anadir"). Keeps the
  /// character count so prefixes can be dropped from the original text; falls back to plain lower-casing
  /// in the rare case folding changes the length.
  static func foldKeepingLength(_ text: String) -> String {
    let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    return folded.count == text.count ? folded : text.lowercased()
  }

  static func normalize(_ text: String) -> String {
    let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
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
      "el sitio es ", "la propiedad es ", "cambiar el sitio a ", "sitio ", "propiedad ",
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
    if folded.contains("station") || folded.contains("estacion") || folded.contains(" sta ") || folded.hasSuffix(" sta") { return nil }
    let prefixes = [
      "switch to controller ", "change to controller ", "set controller ", "use controller ",
      "current controller ", "controller is ", "controllers ", "controller ",
      "cambiar a controlador ", "cambia a controlador ", "usar controlador ", "controlador es ", "controladores ", "controlador ",
    ]
    for p in prefixes {
      if folded == p.trimmingCharacters(in: .whitespaces) { return nil }
      if folded.hasPrefix(p) {
        let name = String(folded.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
        guard PunchItem.cleanTag(name) != nil else { return nil }
        // Leftover must look like a name, not a problem ("controller A is leaking").
        if name.split(separator: " ").count > 6 { return nil }
        let leftoverHasIssue = ["leak", "broke", "broken", "flood", "clog", "damage", "issue", "problem", "not working", "is down",
                              "fuga", "roto", "rota", "inundad", "tapad", "danad", "problema", "no funciona", "no sirve"]
          .contains { folded.contains($0) }
        if leftoverHasIssue { return nil }
        // Preserve the speaker's capitalization from the original when possible.
        return PunchFieldParser.controllerName(from: original) ?? PunchItem.cleanTag(name)
      }
    }
    return nil
  }
}
