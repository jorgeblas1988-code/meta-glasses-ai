import AVFoundation
import SwiftUI

struct SettingsView: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject var assistant: AssistantCoordinator
  @EnvironmentObject var assist: ConversationAssistCoordinator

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
  @AppStorage(ConversationAssistKeys.workContext) private var assistWorkContext = ""
  @AppStorage(ConversationAssistKeys.volume) private var assistVolume = ConversationAssistSettings.defaultVolume
  @AppStorage(ConversationAssistKeys.chime) private var assistChime = true
  @AppStorage(ConversationAssistKeys.smallTalk) private var assistSmallTalk = SmallTalkPolicy.ignore.rawValue
  @AppStorage(ConversationAssistKeys.replyLanguage) private var assistReplyLanguage = ReplyLanguageChoice.asker.rawValue
  @AppStorage(ConversationAssistKeys.saveHistory) private var assistSaveHistory = false
  @AppStorage(MeetingPreferences.Keys.preferred) private var preferredDevice = PreferredAudioDevice.automatic.rawValue
  @AppStorage(MeetingPreferences.Keys.save) private var saveMeetings = false
  @AppStorage(MeetingPreferences.Keys.idleMinutes) private var meetingIdleMinutes = Double(MeetingPreferences.defaultIdleMinutes)
  @State private var hasVoiceProfile = false
  @State private var showJBQRScanner = false
  @State private var pendingJBQRCode: String?
  @State private var jbScannerError: String?
  @State private var showWakeTrainer = false
  @State private var learnedNames: [String] = []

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

        Section("Conversation Assist") {
          Text("My work context")
          TextEditor(text: $assistWorkContext).frame(minHeight: 80)
          Text("Optional. Used when someone asks you about your work — for example irrigation and water management, controllers, and site walks. It is sent with the question, not stored as audio.")
            .font(.footnote).foregroundStyle(.secondary)
          VStack(alignment: .leading) {
            Text("Whisper volume \(Int((assistVolume * 100).rounded()))%")
            Slider(value: $assistVolume, in: ConversationAssistSettings.minVolume...ConversationAssistSettings.maxVolume, step: 0.05)
          }
          Toggle("Soft chime before the answer", isOn: $assistChime)
          Picker("Small talk", selection: $assistSmallTalk) {
            Text("Ignore").tag(SmallTalkPolicy.ignore.rawValue)
            Text("Brief reply").tag(SmallTalkPolicy.brief.rawValue)
          }
          Text("“How are you?” and “¿qué tal?” can be ignored or get a one-line reply. Real questions are unchanged.")
            .font(.footnote).foregroundStyle(.secondary)
          Picker("Answer language", selection: $assistReplyLanguage) {
            Text("Asker’s language").tag(ReplyLanguageChoice.asker.rawValue)
            Text("Always English").tag(ReplyLanguageChoice.english.rawValue)
          }
          Toggle("Keep session history on this phone", isOn: $assistSaveHistory)
          Text("History is the question and answer text only. Audio is never saved. Turn this off and use Clear all on the history screen to drop it.")
            .font(.footnote).foregroundStyle(.secondary)
          Text("Conversation Assist is separate from the wake word. It whispers through the glasses with the Grok voice selected above, at this volume. Your voice profile, if you enroll one on the main screen, is a pitch number only — the recording is discarded.")
            .font(.footnote).foregroundStyle(.secondary)
          if hasVoiceProfile {
            Button("Forget my voice profile", role: .destructive) {
              ConversationAssistSettings.clearVoiceProfile()
              hasVoiceProfile = false
            }
          }
        }

        Section("Audio device") {
          Picker("Preferred microphone", selection: $preferredDevice) {
            ForEach(PreferredAudioDevice.allCases, id: \.rawValue) { Text($0.displayName).tag($0.rawValue) }
          }
          Text("Works with Meta glasses, AirPods, wired EarPods, any Bluetooth headset, or the iPhone microphone. The status line names whatever is actually connected. Headset play/pause repeats the last Conversation Assist answer. A2DP is still not requested, because it drops the microphone.")
          Button("Reset audio settings") {
            preferredDevice = PreferredAudioDevice.automatic.rawValue
            assist.resetAudioSettings()
          }
            .font(.footnote).foregroundStyle(.secondary)
        }

        Section("Meeting transcript") {
          Toggle("Save meetings on this phone", isOn: $saveMeetings)
          VStack(alignment: .leading) {
            Text("Ask to end after \(Int(meetingIdleMinutes)) minutes of silence")
            Slider(value: $meetingIdleMinutes, in: 5...120, step: 5)
          }
          Text("One meeting stays open when you leave Zoom and walk into the room. iOS cannot record Zoom’s audio while Zoom holds the microphone, so that part is imported afterward from a .vtt or .txt. Audio is never saved. Zoom cloud download is off and stores no login.")
            .font(.footnote).foregroundStyle(.secondary)
        }

        Section("Punch list") {
          VStack(alignment: .leading) {
            Text("Auto-stop after \(punchListAutoStopMinutes) minutes")
            Slider(value: punchAutoStop, in: 5...120, step: 5)
          }
          Text("During a punch list the screen may lock; listening stays on through the audio background mode. Each spoken note is saved on this phone (photo, controller, station, description). “Done / Send” or “Hey Jarvis, done” can upload a finished list to your JB inbox; the local copy stays on the phone.")
            .font(.footnote).foregroundStyle(.secondary)
        }

        Section("Behavior") {
          Toggle("Keep screen awake while listening (Q&A only; punch list lets the screen lock)", isOn: $keepScreenAwake)
          Toggle("Allow phone mic/speaker fallback (testing)", isOn: $allowPhoneMic)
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
        hasVoiceProfile = ConversationAssistSettings.load().voiceProfile != nil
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
