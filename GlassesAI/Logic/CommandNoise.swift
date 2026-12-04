import Foundation

/// Speech recognisers often put a stray word in front of a command ("a start the punch list", "uh, done",
/// "pues listo", "hey JB done"). This strips such leading noise so commands still match. It is used ONLY to
/// detect commands — item text keeps its original words ("a broken head" stays "a broken head").
public enum CommandNoise {
  /// Single leading words that carry no meaning (compared case/accent/punctuation-insensitively).
  static let noiseWords: Set<String> = [
    "a", "uh", "um", "umm", "uhm", "er", "ah", "eh", "ok", "okay", "and", "so", "then", "well",
    "este", "pues", "bueno", "entonces", "y", "ey", "oye", "hey", "hay", "jb",
  ]
  /// Multi-word noise, longest first.
  static let noisePhrases: [[String]] = [
    ["hey", "jay", "bee"], ["oye", "jota", "be"], ["ey", "jota", "be"], ["hey", "j", "b"],
    ["o", "sea"], ["hey", "jb"], ["oye", "jb"], ["ey", "jb"], ["jay", "bee"], ["j", "b"], ["all", "right"],
  ]

  static func key(_ word: String) -> String {
    let folded = word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
  }

  /// Removes leading noise words. Returns the remaining text with its original spelling (may be empty).
  public static func strip(_ text: String) -> String {
    var words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    var removed = true
    while removed, !words.isEmpty {
      removed = false
      for phrase in noisePhrases where words.count >= phrase.count {
        if zip(words, phrase).allSatisfy({ key($0) == $1 }) {
          words.removeFirst(phrase.count)
          removed = true
          break
        }
      }
      if removed { continue }
      if let first = words.first, noiseWords.contains(key(first)) || key(first).isEmpty {
        words.removeFirst()
        removed = true
      }
    }
    return words.joined(separator: " ")
  }
}

/// Which questions need a photo from the glasses. Photos are taken AFTER the question has been heard,
/// never while the microphone is listening.
public enum PhotoCue {
  static let phrases = [
    // English
    "looking at", "look at", "looking for", "what do you see", "can you see", "do you see", "you see this",
    "what is this", "what is that", "what is these", "what is those", "whats this", "whats that", "what are these", "what are those",
    "what s this", "what s that", "who is this", "who is that", "which one", "what color", "what colour", "how many",
    "describe", "read this", "read that", "read it", "what does this say", "what does that say", "what does it say",
    "photo", "picture", "take a look", "identify", "is this", "is that", "does this", "does that", "check this", "check that",
    "in front of me", "right here", "over here", "over there",
    "add issue", "add an issue", "add a issue", "new issue", "log issue",
    // Spanish
    "que es esto", "que es eso", "que es esta", "que es este", "que son estos", "que son esos", "que estoy viendo", "que estoy mirando",
    "que ves", "que puedes ver", "puedes ver", "mira esto", "mira eso", "mira esta", "mira este", "describe esto", "describe eso",
    "lee esto", "lee eso", "lee esta", "que dice", "de que color", "cuantos", "cuantas", "foto", "imagen", "identifica",
    "quien es", "es esto", "es eso", "esta bien esto", "enfrente de mi", "aqui", "por aqui",
    "agregar problema", "agregar un problema", "agrega un problema", "anadir problema", "anadir un problema", "nuevo problema",
  ]

  /// True when the (spoken) question refers to something the user is looking at.
  public static func needsPhoto(_ question: String) -> Bool {
    let folded = " " + normalized(question) + " "
    return phrases.contains { folded.contains(" " + $0 + " ") }
  }

  static func normalized(_ text: String) -> String {
    let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    let chars = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
    return String(chars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }
}

/// Recognises "the API key was rejected" so the app can show/speak one clear message instead of the raw error.
public enum APIKeyProblem {
  public static func isKeyRejection(status: Int, message: String) -> Bool {
    if status == 401 || status == 403 { return true }
    guard status == 400 else { return false }
    let m = message.lowercased()
    return m.contains("api key") || m.contains("api-key") || m.contains("apikey") || m.contains("authentication") || m.contains("unauthorized")
  }

  public static func statusLine(provider: String) -> String { "\(provider) key rejected - paste a new key in Settings" }
  public static func spokenLine(provider: String) -> String { "Your \(provider) key was rejected. Open Settings and paste a new key." }
}
