import AVFoundation
import SwiftUI

struct SettingsView: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject var assistant: AssistantCoordinator

  @AppStorage(Keys.provider) private var providerRaw = Defaults.provider
  @AppStorage(Keys.wakePhrase) private var wakePhrase = Defaults.wakePhrase
  @AppStorage(Keys.wakePhrasePreset) private var wakePhrasePresetRaw = Defaults.wakePhrasePreset
  @AppStorage(Keys.customWakePhrase) private var customWakePhrase = Defaults.customWakePhrase
  @AppStorage(Keys.transcribeWithGrok) private var transcribeWithGrok = Defaults.transcribeWithGrok
  @AppStorage(Keys.requireWakePhrase) private var requireWakePhrase = Defaults.requireWakePhrase
  @AppStorage(Keys.systemPrompt) private var systemPrompt = Defaults.systemPrompt
  @AppStorage(Keys.localeID) private var localeID = Defaults.localeID
  @AppStorage(Keys.silenceTimeout) private var silenceTimeout = Defaults.silenceTimeout
  @AppStorage(Keys.includePhoto) private var includePhoto = Defaults.includePhoto
  @AppStorage(Keys.alwaysIncludePhoto) private var alwaysIncludePhoto = Defaults.alwaysIncludePhoto
  @AppStorage(Keys.searchWeb) private var searchWeb = Defaults.searchWeb
  @AppStorage(Keys.imageDetail) private var imageDetail = Defaults.imageDetail
  @AppStorage(Keys.requireOnDevice) private var requireOnDevice = Defaults.requireOnDevice
  @AppStorage(Keys.allowPhoneMic) private var allowPhoneMic = Defaults.allowPhoneMic
  @AppStorage(Keys.keepScreenAwake) private var keepScreenAwake = Defaults.keepScreenAwake
  @AppStorage(Keys.playEarcon) private var playEarcon = Defaults.playEarcon
  @AppStorage(Keys.speechRate) private var speechRate = Defaults.speechRate
  @AppStorage(Keys.voiceID) private var voiceID = Defaults.voiceID
  @AppStorage(Keys.voiceEngine) private var voiceEngineRaw = Defaults.voiceEngine
  @AppStorage(Keys.grokVoiceID) private var grokVoiceID = Defaults.grokVoiceID
  @AppStorage(Keys.grokSpeechSpeed) private var grokSpeechSpeed = Defaults.grokSpeechSpeed
  @AppStorage(Keys.rememberTurns) private var rememberTurns = Defaults.rememberTurns
  @AppStorage(Keys.punchListAutoStopMinutes) private var punchListAutoStopMinutes = Defaults.punchListAutoStopMinutes
  @State private var showJBQRScanner = false
  @State private var pendingJBQRCode: String?
  @State private var jbScannerError: String?
  @State private var showWakeTrainer = false
  @State private var learnedNames: [String] = []
  @AppStorage(Keys.jarvisBridgeEnabled) private var jarvisBridgeEnabled = true
  @AppStorage(Keys.jarvisLanURL) private var jarvisLanURL = Defaults.jarvisLanURL
  @AppStorage(Keys.jarvisTailscaleURL) private var jarvisTailscaleURL = Defaults.jarvisTailscaleURL
  @State private var jarvisTokenDraft = ""
  @State private var jarvisTokenSaved = KeychainStore.hasValue(account: JarvisBridgeClient.tokenAccount)
  @State private var jarvisTestResult = ""
  @State private var jarvisTesting = false

  private var punchAutoStop: Binding<Double> {
    Binding(
      get: { Double(punchListAutoStopMinutes) },
      set: { punchListAutoStopMinutes = Int($0.rounded()) }
    )
  }


  private var wakeChoice: WakePhraseChoice {
    WakePhraseChoice.load(presetRaw: wakePhrasePresetRaw, phrase: wakePhrase, customPhrase: customWakePhrase)
  }

  private var wakePresetBinding: Binding<WakePhrasePreset> {
    Binding(
      get: { wakeChoice.preset },
      set: { applyWakeChoice(wakeChoice.selecting($0)) }
    )
  }

  private var customWakePhraseBinding: Binding<String> {
    Binding(
      get: { customWakePhrase },
      set: { applyWakeChoice(wakeChoice.updatingCustom($0)) }
    )
  }

  private func applyWakeChoice(_ next: WakePhraseChoice) {
    let presetChanged = wakePhrasePresetRaw != next.preset.rawValue
    wakePhrasePresetRaw = next.preset.rawValue
    wakePhrase = next.phrase
    customWakePhrase = next.customPhrase
    // Switching presets (or leaving Custom) drops names that no longer match.
    // Editing the custom text does not wipe mid-keystroke; names stay tied to the trained phrase.
    if presetChanged {
      let bank = LearnedWakeAliasStore.load()
      if !bank.phrase.isEmpty, !bank.phraseMatches(next.phrase) {
        LearnedWakeAliasStore.clear()
      }
    }
    refreshLearned()
  }

  private func refreshLearned() {
    learnedNames = LearnedWakeAliasStore.names(for: wakePhrase)
  }

  private func removeLearned(_ name: String) {
    let bank = LearnedWakeAliasStore.load()
    LearnedWakeAliasStore.save(bank.removing(name))
    refreshLearned()
  }

  private func resetLearned() {
    LearnedWakeAliasStore.clear()
    refreshLearned()
  }

  private func saveLearned(_ names: [String]) {
    LearnedWakeAliasStore.save(WakeAliasBank(phrase: wakePhrase, names: names))
    refreshLearned()
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("Active AI") {
          Picker("Provider", selection: $providerRaw) {
            ForEach(AIProvider.allCases) { Text($0.displayName).tag($0.rawValue) }
          }
          .pickerStyle(.segmented)
          Text("Both keys can be saved; the one selected here is used for questions. You can also switch on the main screen.")
            .font(.footnote).foregroundStyle(.secondary)
        }

        ForEach(AIProvider.allCases) { provider in
          ProviderSection(provider: provider)
        }

        Section("Wake word") {
          Toggle("Require wake phrase", isOn: $requireWakePhrase)
          Picker("Wake phrase", selection: wakePresetBinding) {
            ForEach(WakePhrasePreset.allCases) { Text($0.label).tag($0) }
          }
          if wakeChoice.showsCustomField {
            TextField("Custom wake phrase", text: customWakePhraseBinding)
              .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !wakeChoice.canStartListening {
              Text("Type a custom wake phrase before listening can start.")
                .font(.footnote).foregroundStyle(.secondary)
            }
            Button("Train wake phrase") { showWakeTrainer = true }
              .disabled(!wakeChoice.canStartListening)
            if learnedNames.isEmpty {
              Text("Apple often hears a custom name as something else (for example “Ozzy” as “Elsie” or “Kelsey”). Train the phrase over the glasses mic so those spellings wake the app.")
                .font(.footnote).foregroundStyle(.secondary)
            } else {
              ForEach(learnedNames, id: \.self) { name in
                HStack {
                  Text(name)
                  Spacer()
                  Button("Remove", role: .destructive) { removeLearned(name) }
                    .font(.footnote)
                }
              }
              Button("Reset learned names", role: .destructive) { resetLearned() }
            }
          }
          Text("When this is on (the default), both Q&A and punch-list listening only act after you say the phrase — for example “Hey Jarvis, what’s leaking?” or “Oye Jarvis, agrega un problema.” Typed notes do not need it. “Hey Jarvis” is the default (a real word, same in Spanish). “Hey JB” and “Oye JB” still work as a backup, including mis-hearings like “hey judy” or “hey jervis”. Pick Custom to type your own phrase; it stays selected even if the text matches a built-in name. After you type a custom phrase, use Train wake phrase (3–5 times, glasses mic if connected) so Apple’s mis-hearings become aliases. Changing or retraining the phrase replaces them. Start listening before you lock the phone; Low Power Mode can still pause background listening. “Tell JB …” / “Ask JB …” is unchanged. Turn the phrase off to act on every utterance.")
            .font(.footnote).foregroundStyle(.secondary)
          Picker("Language", selection: $localeID) {
            ForEach(ListeningLanguage.options, id: \.id) { Text($0.label).tag($0.id) }
          }
          if ListeningLanguage.isBilingual(localeID) {
            Text("Uses one recognizer at a time (iPhones can't run two). It listens for “Hey Jarvis” or “Oye Jarvis” in English, then switches to English or Spanish for the question. English is the primary and is never dropped.")
              .font(.footnote).foregroundStyle(.secondary)
          }
          Toggle("Transcribe the question with Grok", isOn: $transcribeWithGrok)
          Text("After you finish speaking, the question audio is sent to Grok Speech-to-Text (about $0.10/hour, roughly $0.0003 per question) using your xAI key. If that fails, the on-device recognizer is used. This is much more accurate over the glasses microphone.")
            .font(.footnote).foregroundStyle(.secondary)
          VStack(alignment: .leading) {
            Text("End of question after \(silenceTimeout, specifier: "%.1f") s of silence")
            Slider(value: $silenceTimeout, in: 0.8...4.0, step: 0.1)
          }
          Toggle("Require on-device speech recognition", isOn: $requireOnDevice)
        }

        Section("Search") {
          Toggle("Search the web when needed", isOn: $searchWeb)
          Text("Grok (xAI) can search the web and X when a question needs current information: news, weather, scores, prices, what people are saying. It decides on its own and only searches when needed; each question is capped at 3 search rounds and about 50 searches / 200 X posts a day (roughly $1 at most). Turn this off to answer from Grok's own knowledge only. Not used with ChatGPT.")
            .font(.footnote).foregroundStyle(.secondary)
        }

        Section("Camera") {
          Toggle("Use the glasses camera", isOn: $includePhoto)
          if includePhoto {
            Toggle("Always include a photo", isOn: $alwaysIncludePhoto)
            Text("The photo is taken AFTER you finish speaking (the mic is paused, so the camera never competes with listening). By default it is only taken when the question is about what you're looking at (“what am I looking at”, “qué es esto”, “read this”…) and for punch-list items. Turn this on to attach one to every question.")
              .font(.footnote).foregroundStyle(.secondary)
          }
          Picker("Image detail", selection: $imageDetail) {
            Text("auto").tag("auto"); Text("low (faster)").tag("low"); Text("high (reads small text)").tag("high")
          }
        }

        Section("Voice") {
          Picker("Engine", selection: $voiceEngineRaw) {
            ForEach(VoiceEngine.allCases) { Text($0.displayName).tag($0.rawValue) }
          }
          .pickerStyle(.segmented)
          if voiceEngineRaw == VoiceEngine.grok.rawValue {
            if !hasXAIKey {
              Text("Save an xAI API key above to use Grok's voice. Until then, replies use the iPhone voice. Grok's voice still works when ChatGPT is the selected AI, as long as the xAI key is saved.")
                .font(.footnote).foregroundStyle(.secondary)
            }
            Picker("Grok voice", selection: $grokVoiceID) {
              ForEach(GrokVoice.allCases) { Text($0.displayName).tag($0.rawValue) }
            }
            VStack(alignment: .leading) {
              Text("Speech speed \(grokSpeechSpeed, specifier: "%.2f")×")
              Slider(value: $grokSpeechSpeed, in: GrokTTS.minSpeed...GrokTTS.maxSpeed, step: 0.05)
            }
            Text("If the internet is down or the request times out, the app falls back to the iPhone voice. About $15 per million characters (well under a penny per reply).")
              .font(.footnote).foregroundStyle(.secondary)
          } else {
            Picker("Voice", selection: $voiceID) {
              Text("Default").tag("")
              ForEach(Speaker.availableVoices(localeID: localeID), id: \.identifier) { v in
                Text("\(v.name) (\(qualityName(v.quality)))").tag(v.identifier)
              }
            }
            VStack(alignment: .leading) {
              Text("Speech speed")
              Slider(value: Binding(get: { Double(speechRate) }, set: { speechRate = $0 }),
                     in: Double(AVSpeechUtteranceMinimumSpeechRate)...Double(AVSpeechUtteranceMaximumSpeechRate))
            }
            Text("Download an Enhanced or Premium voice in Settings → Accessibility → Read & Speak → Voices for better quality.")
              .font(.footnote).foregroundStyle(.secondary)
          }
          Toggle("Beep when the wake word is heard", isOn: $playEarcon)
          Stepper("Remember last \(rememberTurns) exchanges", value: $rememberTurns, in: 0...10)
        }

        Section("Punch list") {
          VStack(alignment: .leading) {
            Text("Auto-stop after \(punchListAutoStopMinutes) minutes")
            Slider(value: punchAutoStop, in: 5...120, step: 5)
          }
          Text("During a punch list the screen may lock; listening stays on through the audio background mode. Each spoken note is saved on this phone (photo, controller, station, description). “Done / Send” or “Hey Jarvis, done” can upload a finished list to your JB inbox; the local copy stays on the phone.")
            .font(.footnote).foregroundStyle(.secondary)
        }

        Section("Jarvis Bridge (ROG Ally)") {
          Toggle("Send questions to Jarvis on the Ally", isOn: $jarvisBridgeEnabled)
          TextField("LAN URL (e.g. http://192.168.1.20:8765)", text: $jarvisLanURL)
            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
          TextField("Tailscale URL (e.g. http://100.x.y.z:8765)", text: $jarvisTailscaleURL)
            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
          SecureField(jarvisTokenSaved ? "Bearer token saved — type to replace" : "Bearer token (optional)", text: $jarvisTokenDraft)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
          HStack {
            Button("Save token") {
              do {
                try KeychainStore.set(jarvisTokenDraft, account: JarvisBridgeClient.tokenAccount)
                jarvisTokenDraft = ""
                jarvisTokenSaved = KeychainStore.hasValue(account: JarvisBridgeClient.tokenAccount)
              } catch { jarvisTestResult = "Couldn't save token: \(error.localizedDescription)" }
            }
            .disabled(jarvisTokenDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            if jarvisTokenSaved {
              Button("Remove token", role: .destructive) {
                KeychainStore.delete(account: JarvisBridgeClient.tokenAccount)
                jarvisTokenSaved = false
              }
            }
          }
          .buttonStyle(.bordered)
          Button(jarvisTesting ? "Testing…" : "Test Ally Connection") {
            jarvisTesting = true
            jarvisTestResult = ""
            let lan = jarvisLanURL, ts = jarvisTailscaleURL
            let token = jarvisTokenDraft.trimmingCharacters(in: .whitespaces).isEmpty
              ? JarvisBridgeClient.savedToken : jarvisTokenDraft
            Task {
              let r = await JarvisBridgeClient.shared.probeHealth(lanURL: lan, tailscaleURL: ts, token: token)
              if let report = r.report { jarvisTestResult = "✅ " + report.summary }
              else { jarvisTestResult = "❌ Ally not reachable — " + r.failures.joined(separator: "; ") }
              jarvisTesting = false
            }
          }
          .disabled(jarvisTesting)
          if !jarvisTestResult.isEmpty { Text(jarvisTestResult).font(.footnote) }
          Text("Tries the LAN URL first (about 1.5 s), then Tailscale (about 2 s), so it works on home Wi-Fi and over cellular. If the Ally can't be reached, questions fall back to the built-in Grok voice loop. The token is stored in the Keychain.")
            .font(.footnote).foregroundStyle(.secondary)
        }

        Section("Behavior") {
          Toggle("Keep screen awake while listening (Q&A only; punch list lets the screen lock)", isOn: $keepScreenAwake)
          Toggle("Use iPhone mic/speaker when no glasses or AirPods are connected", isOn: $allowPhoneMic)
        }

        Section("System prompt") {
          TextEditor(text: $systemPrompt).frame(minHeight: 120)
          Button("Reset to default") { systemPrompt = Defaults.systemPrompt }
        }

        JBLinkSettingsView(showScanner: $showJBQRScanner, pendingQRCode: $pendingJBQRCode, scannerError: $jbScannerError)

        Section("Diagnostics") {
          LabeledContent("Build", value: Build.flavorDescription)
          LabeledContent("MetaAppID", value: Build.metaAppID.isEmpty ? "(empty = Developer Mode)" : Build.metaAppID)
          Button("Show audio route") { audioRoute = AudioRoute.snapshot().summary }
          if !audioRoute.isEmpty { Text(audioRoute).font(.footnote) }
        }
      }
      .navigationTitle("Settings")
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
      .onAppear {
        Defaults.seedWakePhrasePresetIfNeeded()
        refreshLearned()
      }
      .sheet(isPresented: $showWakeTrainer) {
        WakeTrainingView(
          phrase: wakePhrase,
          requireOnDevice: requireOnDevice,
          allowPhoneFallback: allowPhoneMic,
          onSaved: saveLearned
        )
        .environmentObject(assistant)
      }
    }
    .fullScreenCover(isPresented: $showJBQRScanner) {
        NavigationStack {
          QRScannerView(
            onCode: { code in
              showJBQRScanner = false
              pendingJBQRCode = code
            },
            onError: { err in
              showJBQRScanner = false
              jbScannerError = err
            }
          )
          .ignoresSafeArea()
          .navigationTitle("Scan QR")
          .navigationBarTitleDisplayMode(.inline)
          .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showJBQRScanner = false } } }
        }
      }
  }

  @State private var audioRoute = ""

  private var hasXAIKey: Bool { KeychainStore.hasValue(account: AIProvider.xai.keychainAccount) }

  private func qualityName(_ q: AVSpeechSynthesisVoiceQuality) -> String {
    switch q { case .premium: return "premium"; case .enhanced: return "enhanced"; default: return "standard" }
  }
}

/// One provider's key (Keychain), model, base URL and reasoning effort.
private struct ProviderSection: View {
  let provider: AIProvider
  @AppStorage private var model: String
  @AppStorage private var baseURL: String
  @AppStorage private var reasoning: String
  @State private var keyDraft = ""
  @State private var hint: String?
  @State private var message: String?

  init(provider: AIProvider) {
    self.provider = provider
    _model = AppStorage(wrappedValue: provider.defaultModel, provider.modelKey)
    _baseURL = AppStorage(wrappedValue: provider.defaultBaseURL, provider.baseURLKey)
    _reasoning = AppStorage(wrappedValue: provider.defaultReasoningEffort, provider.reasoningKey)
  }

  var body: some View {
    Section(provider.displayName) {
      SecureField("API key", text: $keyDraft)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .textContentType(.password)
      HStack {
        Button("Save key") { save() }.disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
        Spacer()
        if hint != nil { Button("Remove", role: .destructive) { remove() } }
      }
      .buttonStyle(.bordered)
      if let hint { Label("Stored in Keychain \(hint)", systemImage: "lock.fill").font(.footnote).foregroundStyle(.green) }
      if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
      Link("Get a key", destination: provider.keyHelpURL).font(.footnote)

      TextField("Model", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled()
      TextField("Base URL", text: $baseURL).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
      TextField("Reasoning effort (blank = don't send)", text: $reasoning).textInputAutocapitalization(.never).autocorrectionDisabled()
      Button("Reset model / URL / effort to defaults") {
        model = provider.defaultModel; baseURL = provider.defaultBaseURL; reasoning = provider.defaultReasoningEffort
      }.font(.footnote)
    }
    .onAppear { hint = KeychainStore.maskedHint(account: provider.keychainAccount) }
  }

  private func save() {
    do {
      try KeychainStore.set(keyDraft, account: provider.keychainAccount)
      keyDraft = ""
      hint = KeychainStore.maskedHint(account: provider.keychainAccount)
      message = nil
    } catch { message = error.localizedDescription }
  }

  private func remove() {
    KeychainStore.delete(account: provider.keychainAccount)
    hint = nil
    message = "Key removed."
  }
}
