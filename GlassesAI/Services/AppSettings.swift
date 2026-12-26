import Foundation

/// UserDefaults keys + defaults. Views bind with @AppStorage(Keys.x); the assistant reads a
/// snapshot with `AppSettings.load()` each time it starts listening.
enum Keys {
  static let provider = "provider"
  static let wakePhrase = "wakePhrase"
  static let wakePhrasePreset = "wakePhrasePreset"
  static let customWakePhrase = "customWakePhrase"
  static let transcribeWithGrok = "transcribeWithGrok"
  static let requireWakePhrase = "requireWakePhrase"
  static let jbWebhookURL = "jbWebhookURL"
  static let sendNonTrivialToJB = "sendNonTrivialToJB"
  static let routeWorkToJB = "routeWorkToJB"
  static let systemPrompt = "systemPrompt"
  static let localeID = "localeID"
  static let silenceTimeout = "silenceTimeout"
  static let includePhoto = "includePhoto"
  static let alwaysIncludePhoto = "alwaysIncludePhoto"
  static let searchWeb = "searchWeb"
  static let imageDetail = "imageDetail"
  static let requireOnDevice = "requireOnDevice"
  static let allowPhoneMic = "allowPhoneMic"
  static let keepScreenAwake = "keepScreenAwake"
  static let playEarcon = "playEarcon"
  static let speechRate = "speechRate"
  static let voiceID = "voiceID"
  static let voiceEngine = "voiceEngine"
  static let grokVoiceID = "grokVoiceID"
  static let grokSpeechSpeed = "grokSpeechSpeed"
  static let rememberTurns = "rememberTurns"
  static let punchListAutoStopMinutes = "punchListAutoStopMinutes"
  static let learnedWakeAliases = "learnedWakeAliases"
  // Jarvis Bridge (iPhone -> Jarvis on the ROG Ally)
  static let jarvisBridgeEnabled = "jarvisBridgeEnabled"
  static let jarvisLanURL = "jarvisLanURL"
  static let jarvisTailscaleURL = "jarvisTailscaleURL"
  /// Always-Listening: keep wake-word listening on (and resume it after Push-to-Talk).
  static let alwaysListening = "alwaysListening"
}

enum Defaults {
  static let provider = AIProvider.xai.rawValue
  static let wakePhrase = WakePhrasePreset.defaultPhrase
  static let wakePhrasePreset = WakePhrasePreset.jarvis.rawValue
  static let customWakePhrase = ""
  static let transcribeWithGrok = true   // v1.1.7: Grok STT for the question, $0.10/hr (~$0.0003 per question)
  static let requireWakePhrase = true
  static let jbWebhookURL = ""
  static let sendNonTrivialToJB = false
  static let routeWorkToJB = true          // v1.1.6: questions about Jorge's own work/data go to JB automatically
  static let systemPrompt = """
    You are a voice assistant living in the user's smart glasses. If an image is attached, it is \
    what the user is looking at right now through the glasses camera. Answer out loud in one to \
    three short, natural sentences. No markdown, no lists, no emojis. If the image is unclear, say so briefly. \
    Answer in the same language the user spoke (English or Spanish).
    """
  /// "English + Spanish": listens for both at once. Single languages are still in the picker.
  static let localeID = ListeningLanguage.bilingualID
  static let silenceTimeout = 1.8
  static let includePhoto = true
  static let alwaysIncludePhoto = false   // false: only take a photo when the question is about what the user sees
  static let imageDetail = "auto"
  static let searchWeb = true             // v1.1.6: Grok may search the web / X when a question needs live info
  static let requireOnDevice = true
  /// Jarvis Bridge: fall back to the iPhone mic/speaker automatically when no Bluetooth HFP
  /// headset (Meta glasses or AirPods) is connected. Turn off to require the glasses mic.
  static let allowPhoneMic = true
  static let keepScreenAwake = true
  static let playEarcon = true
  static let speechRate = 0.5          // AVSpeechUtteranceDefaultSpeechRate
  static let voiceID = ""
  static let voiceEngine = VoiceEngine.grok.rawValue  // used when an xAI key is saved
  static let grokVoiceID = GrokVoice.ara.rawValue
  static let grokSpeechSpeed = GrokTTS.defaultSpeed
  static let rememberTurns = 4         // question/answer pairs
  static let punchListAutoStopMinutes = 60
  static let jarvisLanURL = ""
  static let jarvisTailscaleURL = ""
  static let alwaysListening = false

  static func registerAll() {
    var d: [String: Any] = [
      Keys.provider: provider, Keys.wakePhrase: wakePhrase, Keys.requireWakePhrase: requireWakePhrase, Keys.transcribeWithGrok: transcribeWithGrok,
      Keys.jbWebhookURL: jbWebhookURL, Keys.sendNonTrivialToJB: sendNonTrivialToJB, Keys.routeWorkToJB: routeWorkToJB,
      Keys.systemPrompt: systemPrompt,
      Keys.localeID: localeID, Keys.silenceTimeout: silenceTimeout, Keys.includePhoto: includePhoto, Keys.alwaysIncludePhoto: alwaysIncludePhoto, Keys.searchWeb: searchWeb,
      Keys.imageDetail: imageDetail, Keys.requireOnDevice: requireOnDevice, Keys.allowPhoneMic: allowPhoneMic,
      Keys.keepScreenAwake: keepScreenAwake, Keys.playEarcon: playEarcon, Keys.speechRate: speechRate,
      Keys.voiceID: voiceID, Keys.voiceEngine: voiceEngine, Keys.grokVoiceID: grokVoiceID,
      Keys.grokSpeechSpeed: grokSpeechSpeed, Keys.rememberTurns: rememberTurns,
      Keys.punchListAutoStopMinutes: punchListAutoStopMinutes,
      Keys.jarvisLanURL: jarvisLanURL, Keys.jarvisTailscaleURL: jarvisTailscaleURL,
      Keys.alwaysListening: alwaysListening,
    ]
    for p in AIProvider.allCases {
      d[p.modelKey] = p.defaultModel
      d[p.baseURLKey] = p.defaultBaseURL
      d[p.reasoningKey] = p.defaultReasoningEffort
    }
    UserDefaults.standard.register(defaults: d)
    migrateLanguageDefault()
    migrateWakePhraseJarvis()
    seedWakePhrasePresetIfNeeded()
  }

  /// v1.1.7: the default wake phrase became "Hey Jarvis". Installs that still have the old default
  /// ("Hey JB") move over once; a user who picked "Hey JB" from the new picker after this flag is set is left alone.
  /// An explicit Custom choice is never overwritten, even if the custom phrase is still empty.
  private static func migrateWakePhraseJarvis() {
    let ud = UserDefaults.standard
    let flag = "migratedWakeJarvis117"
    let already = ud.bool(forKey: flag)
    let current = ud.string(forKey: Keys.wakePhrase) ?? ""
    let next = WakePhraseChoice.phraseAfterJarvisMigration(
      alreadyMigrated: already,
      storedPresetRaw: ud.string(forKey: Keys.wakePhrasePreset),
      storedPhrase: current
    )
    if next != current { ud.set(next, forKey: Keys.wakePhrase) }
    if !already { ud.set(true, forKey: flag) }
  }

  /// v1.1.8: persist the picker preset so Custom stays selected. 1.1.7 installs have no key yet,
  /// so infer it from the stored phrase once. Do not register a default for this key — that would
  /// hide "unset" and make a custom or "JB listen" upgrade look like Hey Jarvis.
  static func seedWakePhrasePresetIfNeeded(_ d: UserDefaults = .standard) {
    if d.object(forKey: Keys.wakePhrasePreset) != nil { return }
    let phrase = d.string(forKey: Keys.wakePhrase) ?? Defaults.wakePhrase
    let custom = d.string(forKey: Keys.customWakePhrase)
    let choice = WakePhraseChoice.load(presetRaw: nil, phrase: phrase, customPhrase: custom)
    d.set(choice.preset.rawValue, forKey: Keys.wakePhrasePreset)
    if choice.preset == .custom {
      let existing = (custom ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if existing.isEmpty { d.set(choice.customPhrase, forKey: Keys.customWakePhrase) }
    }
  }

  /// v1.1.3: the default Language became "English + Spanish". Installs that still have the old
  /// default ("en-US") stored move over once; any other choice is left alone.
  private static func migrateLanguageDefault() {
    let ud = UserDefaults.standard
    let flag = "migratedBilingualDefault113"
    guard !ud.bool(forKey: flag) else { return }
    if ud.string(forKey: Keys.localeID) == "en-US" { ud.removeObject(forKey: Keys.localeID) }
    ud.set(true, forKey: flag)
  }
}

struct ProviderConfig {
  var provider: AIProvider
  var model: String
  var baseURL: String
  var reasoningEffort: String
  var apiKey: String?
}

struct AppSettings {
  var provider: AIProvider
  var wakePhrase: String
  var requireWakePhrase: Bool
  var transcribeWithGrok: Bool
  var jbWebhookURL: String
  var sendNonTrivialToJB: Bool
  var routeWorkToJB: Bool
  var systemPrompt: String
  var localeID: String
  var silenceTimeout: Double
  var includePhoto: Bool
  var alwaysIncludePhoto: Bool
  var searchWeb: Bool
  var imageDetail: String
  var requireOnDevice: Bool
  var allowPhoneMic: Bool
  var keepScreenAwake: Bool
  var playEarcon: Bool
  var speechRate: Float
  var voiceID: String
  var voiceEngine: VoiceEngine
  var grokVoiceID: String
  var grokSpeechSpeed: Double
  var rememberTurns: Int
  var punchListAutoStopMinutes: Int
  /// nil = never changed by the user (bridge is on whenever a URL is configured).
  var jarvisBridgeEnabledSetting: Bool?
  var jarvisLanURL: String
  var jarvisTailscaleURL: String
  var alwaysListening: Bool

  var jarvisBridgeActive: Bool {
    JarvisBridge.isActive(enabledSetting: jarvisBridgeEnabledSetting, lanURL: jarvisLanURL, tailscaleURL: jarvisTailscaleURL)
  }

  static func load(_ d: UserDefaults = .standard) -> AppSettings {
    AppSettings(
      provider: AIProvider(rawValue: d.string(forKey: Keys.provider) ?? "") ?? .xai,
      wakePhrase: d.string(forKey: Keys.wakePhrase) ?? Defaults.wakePhrase,
      requireWakePhrase: d.object(forKey: Keys.requireWakePhrase) == nil ? Defaults.requireWakePhrase : d.bool(forKey: Keys.requireWakePhrase),
      transcribeWithGrok: d.object(forKey: Keys.transcribeWithGrok) == nil ? Defaults.transcribeWithGrok : d.bool(forKey: Keys.transcribeWithGrok),
      jbWebhookURL: d.string(forKey: Keys.jbWebhookURL) ?? "",
      sendNonTrivialToJB: d.bool(forKey: Keys.sendNonTrivialToJB),
      routeWorkToJB: d.object(forKey: Keys.routeWorkToJB) == nil ? Defaults.routeWorkToJB : d.bool(forKey: Keys.routeWorkToJB),
      systemPrompt: d.string(forKey: Keys.systemPrompt) ?? Defaults.systemPrompt,
      localeID: d.string(forKey: Keys.localeID) ?? Defaults.localeID,
      silenceTimeout: d.double(forKey: Keys.silenceTimeout),
      includePhoto: d.bool(forKey: Keys.includePhoto),
      alwaysIncludePhoto: d.bool(forKey: Keys.alwaysIncludePhoto),
      searchWeb: d.object(forKey: Keys.searchWeb) == nil ? Defaults.searchWeb : d.bool(forKey: Keys.searchWeb),
      imageDetail: d.string(forKey: Keys.imageDetail) ?? Defaults.imageDetail,
      requireOnDevice: d.bool(forKey: Keys.requireOnDevice),
      allowPhoneMic: d.object(forKey: Keys.allowPhoneMic) == nil ? Defaults.allowPhoneMic : d.bool(forKey: Keys.allowPhoneMic),
      keepScreenAwake: d.bool(forKey: Keys.keepScreenAwake),
      playEarcon: d.bool(forKey: Keys.playEarcon),
      speechRate: Float(d.double(forKey: Keys.speechRate)),
      voiceID: d.string(forKey: Keys.voiceID) ?? "",
      voiceEngine: VoiceEngine(rawValue: d.string(forKey: Keys.voiceEngine) ?? "") ?? .grok,
      grokVoiceID: d.string(forKey: Keys.grokVoiceID) ?? Defaults.grokVoiceID,
      grokSpeechSpeed: {
        let v = d.double(forKey: Keys.grokSpeechSpeed)
        return v == 0 ? Defaults.grokSpeechSpeed : v
      }(),
      rememberTurns: d.integer(forKey: Keys.rememberTurns),
      punchListAutoStopMinutes: {
        let v = d.integer(forKey: Keys.punchListAutoStopMinutes)
        return v == 0 ? Defaults.punchListAutoStopMinutes : v
      }()
      ,
      jarvisBridgeEnabledSetting: d.object(forKey: Keys.jarvisBridgeEnabled) == nil ? nil : d.bool(forKey: Keys.jarvisBridgeEnabled),
      jarvisLanURL: d.string(forKey: Keys.jarvisLanURL) ?? "",
      jarvisTailscaleURL: d.string(forKey: Keys.jarvisTailscaleURL) ?? "",
      alwaysListening: d.bool(forKey: Keys.alwaysListening)
    )
  }

  func config(for provider: AIProvider, defaults d: UserDefaults = .standard) -> ProviderConfig {
    func nonEmpty(_ s: String?, _ fallback: String) -> String {
      let t = (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return t.isEmpty ? fallback : t
    }
    return ProviderConfig(
      provider: provider,
      model: nonEmpty(d.string(forKey: provider.modelKey), provider.defaultModel),
      baseURL: nonEmpty(d.string(forKey: provider.baseURLKey), provider.defaultBaseURL),
      reasoningEffort: (d.string(forKey: provider.reasoningKey) ?? "").trimmingCharacters(in: .whitespaces),
      apiKey: KeychainStore.get(account: provider.keychainAccount)
    )
  }

  var activeConfig: ProviderConfig { config(for: provider) }
}

/// Today's search usage (calls / X posts), kept locally so the daily cap survives relaunches.
enum SearchBudgetStore {
  private static let key = "searchBudgetToday"
  static func load(_ d: UserDefaults = .standard) -> SearchBudget {
    if let data = d.data(forKey: key), let b = try? JSONDecoder().decode(SearchBudget.self, from: data) { return b }
    return SearchBudget(day: SearchBudget.dayKey())
  }
  static func save(_ b: SearchBudget, _ d: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(b) { d.set(data, forKey: key) }
  }
}


/// Today's background wake-spot STT usage (seconds of audio sent).
enum STTBudgetStore {
  private static let key = "sttWakeSpotBudgetToday"
  static func load(_ d: UserDefaults = .standard) -> STTBudget {
    if let data = d.data(forKey: key), let b = try? JSONDecoder().decode(STTBudget.self, from: data) { return b }
    return STTBudget(day: STTBudget.dayKey())
  }
  static func save(_ b: STTBudget, _ d: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(b) { d.set(data, forKey: key) }
  }
}


enum LearnedWakeAliasStore {
  static func load(_ d: UserDefaults = .standard) -> WakeAliasBank {
    if let data = d.data(forKey: Keys.learnedWakeAliases),
       let bank = try? JSONDecoder().decode(WakeAliasBank.self, from: data) {
      return bank
    }
    return WakeAliasBank(phrase: "", names: [])
  }

  static func save(_ bank: WakeAliasBank, _ d: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(bank) { d.set(data, forKey: Keys.learnedWakeAliases) }
  }

  static func clear(_ d: UserDefaults = .standard) {
    d.removeObject(forKey: Keys.learnedWakeAliases)
  }

  static func names(for phrase: String, _ d: UserDefaults = .standard) -> [String] {
    load(d).names(for: phrase)
  }
}
