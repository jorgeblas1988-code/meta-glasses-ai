import Foundation

/// Decides whether a spoken question is about Jorge's own work/data (→ JB, via the webhook) or something Grok can
/// answer (general knowledge, what the glasses see, quick chat). Cheap keyword rules in English and Spanish; only
/// when the rules are unsure does the app make one tiny yes/no Grok call (`classifierPrompt`).
public enum RouteDecision: Equatable, Sendable {
  /// Grok answers. `question` is the text to send (an "Ask Grok" prefix is removed).
  case grok(question: String)
  /// Send to JB. `explicit` = the user said "tell/ask JB"; otherwise it was auto-routed. `reason` is for the log.
  case jb(explicit: Bool, reason: String)
  /// Rules can't tell; ask the tiny classifier.
  case unsure
}

public enum WorkRouter {
  // MARK: Vocabulary (all matched on accent/case-folded whole words)

  /// Enough on their own.
  static let strongPhrases: [String] = [
    // English
    "nissho", "punch list", "punch lists", "work order", "work orders", "water meter", "water meters",
    "meter reading", "meter readings", "meter number", "water use", "water usage", "water bill",
    "calendar", "my schedule", "our schedule", "on my schedule", "reminder", "reminders", "remind me",
    "appointment", "appointments", "my email", "my emails", "my inbox", "inbox", "new emails", "any emails",
    "my messages", "my texts", "any messages", "who emailed me", "who texted me", "who called me",
    "my files", "my notes", "my meetings", "my meeting", "my properties", "our properties", "my property",
    "our property", "my sites", "our sites", "my tasks", "to do list", "my to do",
    "what did i tell you", "did i tell you", "do you remember", "irrigation controller", "irrigation controllers",
    // Spanish
    "lista de pendientes", "lista de problemas", "orden de trabajo", "ordenes de trabajo", "calendario",
    "mi agenda", "mis citas", "mi cita", "recordatorio", "recordatorios", "recuerdame",
    "mi correo", "mis correos", "mis mensajes", "mis archivos", "mis notas", "mis propiedades", "mis sitios",
    "consumo de agua", "uso de agua", "medidor de agua", "medidores de agua", "lectura del medidor",
    "lecturas de medidores", "lecturas del medidor", "que te dije", "te acuerdas", "controlador de riego",
    "controladores de riego",
  ]

  /// Only count with a possessive ("my/our") or a second work word, because they also mean other things
  /// ("how many feet in a meter", "gas station", "game controller").
  static let weakWords: Set<String> = [
    "controller", "controllers", "station", "stations", "meter", "meters", "reading", "readings", "site", "sites",
    "property", "properties", "schedule", "meeting", "meetings", "email", "emails", "message", "messages",
    "task", "tasks", "notes", "files", "invoice", "invoices", "customer", "customers", "client", "clients",
    "job", "jobs", "crew",
    "controlador", "controladores", "estacion", "estaciones", "medidor", "medidores", "lectura", "lecturas",
    "sitio", "sitios", "propiedad", "propiedades", "horario", "junta", "juntas", "reunion", "reuniones",
    "correo", "correos", "mensaje", "mensajes", "tarea", "tareas", "notas", "archivos", "factura", "facturas",
    "cliente", "clientes", "trabajo", "trabajos",
  ]

  static let possessives: Set<String> = [
    "my", "our", "mine", "mi", "mis", "nuestro", "nuestra", "nuestros", "nuestras",
  ]

  /// Phrases that look like work words but aren't.
  static let notWork: [String] = [
    "gas station", "train station", "radio station", "space station", "police station", "fire station",
    "bus station", "charging station", "weather station", "tv station", "game controller", "xbox controller",
    "playstation controller", "ps5 controller", "ps4 controller", "nintendo controller", "parking meter",
    "estacion de gasolina", "estacion de tren", "estacion de radio", "estacion espacial",
  ]

  /// Topics Grok (with web search) should keep.
  static let generalWords: Set<String> = [
    "weather", "forecast", "news", "score", "scores", "stock", "stocks", "clima", "noticias", "tiempo", "pronostico",
  ]

  /// Property/site phrases: "the weather at my property" is a weather question, not a data question.
  static let softStrong: Set<String> = [
    "my properties", "our properties", "my property", "our property", "my sites", "our sites", "mis propiedades", "mis sitios",
  ]

  /// Irrigation context that makes a single weak word (property, site, controller…) a work question.
  static let irrigationContext: Set<String> = [
    "water", "irrigation", "sprinkler", "sprinklers", "valve", "valves", "zone", "zones", "agua", "riego", "rociador", "rociadores", "valvula",
  ]

  static let deictics: Set<String> = [
    "this", "that", "these", "those", "here", "esto", "eso", "esta", "este", "estos", "esos", "aqui", "look", "see", "mira", "ve",
  ]

  static let grokPrefixes = [
    "ask grok", "hey grok", "ask grock", "pregunta a grok", "preguntale a grok", "pregunta le a grok", "dile a grok",
  ]

  // MARK: Decision

  public static func decide(_ question: String, workRoutingEnabled: Bool) -> RouteDecision {
    let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
    // 1. "Ask Grok …" always stays with Grok.
    if let rest = forcedGrokText(from: trimmed) { return .grok(question: rest.isEmpty ? trimmed : rest) }
    // 2. "Tell JB / Ask JB / Pregúntale a JB …" always goes to JB.
    if AssistantIntent.tellJBText(from: trimmed) != nil { return .jb(explicit: true, reason: "you said “tell/ask JB”") }
    guard workRoutingEnabled else { return .grok(question: trimmed) }

    var folded = " " + AssistantIntent.fold(trimmed) + " "
    var removedLookalike = false
    for phrase in notWork where folded.contains(" " + phrase + " ") {
      folded = folded.replacingOccurrences(of: " " + phrase + " ", with: " ")
      removedLookalike = true
    }
    let words = folded.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard !words.isEmpty else { return .grok(question: trimmed) }
    let wordSet = Set(words)

    // 3. "What is this / look at that": a visual question stays with Grok (the photo is the point).
    if PhotoCue.needsPhoto(trimmed), !wordSet.isDisjoint(with: deictics) || !wordSet.isDisjoint(with: ["look", "see", "mira"]) {
      return .grok(question: trimmed)
    }

    let general = !wordSet.isDisjoint(with: generalWords)

    // 4. Strong work phrases.
    if let hit = strongPhrases.first(where: { folded.contains(" " + $0 + " ") }) {
      if general, softStrong.contains(hit) { return .grok(question: trimmed) }
      return .jb(explicit: false, reason: "work topic: \(hit)")
    }

    // 5. Weak work words.
    let weakHits = words.filter { weakWords.contains($0) }
    let hasPossessive = !wordSet.isDisjoint(with: possessives)
    if !weakHits.isEmpty, !general {
      if hasPossessive || Set(weakHits).count >= 2 || !wordSet.isDisjoint(with: irrigationContext) {
        return .jb(explicit: false, reason: "work topic: \(weakHits.joined(separator: ", "))")
      }
      return .unsure                     // one weak word, e.g. "how many feet in a meter"
    }
    if hasPossessive, !removedLookalike, words.count >= 4, !general, !PhotoCue.needsPhoto(trimmed) { return .unsure }

    return .grok(question: trimmed)
  }

  /// "Ask Grok what the capital of France is" → "what the capital of France is".
  public static func forcedGrokText(from utterance: String) -> String? {
    let denoised = CommandNoise.strip(utterance)
    for text in [utterance, denoised] where !text.isEmpty {
      let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
      let lower = folded.count == text.count ? folded : text.lowercased()
      for p in grokPrefixes.sorted(by: { $0.count > $1.count }) where lower.hasPrefix(p) {
        var rest = text.dropFirst(p.count).trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.hasPrefix(",") { rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return rest
      }
    }
    return nil
  }

  // MARK: Tiny classifier (only for `.unsure`)

  public static let classifierPrompt =
    "You route one spoken question for Jorge, an irrigation and landscape contractor. Reply with ONLY compact JSON: "
    + "{\"jb\":true} if answering needs Jorge's own data or memory (his calendar or schedule, email, messages, sites or properties, "
    + "irrigation controllers, stations, water meters and readings, water use, work orders, punch lists, Nissho, reminders, files, notes); "
    + "otherwise {\"jb\":false} (general knowledge, current events, math, the time or date, what the camera sees, small talk). No other text."

  /// Parses `{"jb":true}` (tolerates code fences / extra text). nil if unreadable.
  public static func parseClassifier(_ raw: String) -> Bool? {
    guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end else { return nil }
    let json = String(raw[start...end])
    guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
    if let b = obj["jb"] as? Bool { return b }
    if let n = obj["jb"] as? NSNumber { return n.boolValue }
    if let s = obj["jb"] as? String { return ["true", "yes", "si"].contains(s.lowercased()) }
    return nil
  }

  // MARK: Spoken acknowledgement

  public static func askingJBLine(language: String?) -> String {
    ListeningLanguage.languageCode(of: language ?? "en") == "es" ? "Le pregunto a JB." : "Asking JB."
  }
}

/// How fast to poll for JB's replies: every 5 s for 5 minutes after a request goes out, then every 10 s.
public enum JBPollPolicy {
  public static let fastInterval: TimeInterval = 5
  public static let normalInterval: TimeInterval = 10
  public static let fastWindow: TimeInterval = 300

  public static func interval(pendingSentAt: [Date], now: Date = Date()) -> TimeInterval {
    pendingSentAt.contains { now.timeIntervalSince($0) < fastWindow } ? fastInterval : normalInterval
  }
}
