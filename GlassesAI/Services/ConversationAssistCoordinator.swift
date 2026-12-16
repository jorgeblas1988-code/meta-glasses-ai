import ActivityKit
import AVFoundation
import Speech
import SwiftUI

/// Always-on Conversation Assist. This type does not reference the wake-word matcher or the
/// Jarvis assistant. The phone mic (glasses HFP when that route is up) stays in `playAndRecord`
/// with `UIBackgroundModes: audio`, including while the phone is locked. Output stays on the
/// glasses HFP speaker: A2DP cannot carry the microphone at the same time, which is why v1.1.7
/// stopped requesting it.
///
/// Audio buffers live only in `UtteranceBuffer` and are discarded after each utterance. Nothing
/// is written to disk or UserDefaults except the voice-profile numbers and the Settings fields.
@MainActor
final class ConversationAssistCoordinator: ObservableObject {
  enum Phase: Equatable {
    case off, listening, paused, thinking, speaking, failed
  }

  struct Exchange: Identifiable, Equatable {
    let id = UUID()
    var question: String
    var answer: String
  }

  struct LogLine: Identifiable, Equatable {
    let id = UUID()
    var at = Date()
    var text: String
  }

  @Published var phase: Phase = .off
  @Published var statusLabel = "Off"
  @Published var liveLine = ""
  @Published var exchanges: [Exchange] = []
  @Published var routeSummary = ""
  @Published var showConsent = false
  @Published var log: [LogLine] = []
  @Published var enrollmentNote = "Voice profile not enrolled — pitch match is off until you enroll."
  @Published var enrollmentProgress: Double = 0
  @Published var enrollmentMessage = ""
  @Published var audioLog: [String] = []
  @Published var timings: [AssistTiming] = []
  @Published var history: [AssistHistoryEntry] = []
  @Published var routeBanner: String?

  var isRunning: Bool {
    switch phase {
    case .off, .failed: return false
    default: return true
    }
  }

  private var enrollmentTask: Task<Void, Never>?
  private var resumeAssistAfterEnroll = false
  private let speaker = Speaker()
  private var client = ChatClient()
  private let meter = LevelMeter()
  private let samples = UtteranceBuffer()
  private let requestBox = SpeechRequestBox()

  private var session = 0
  private var generation = 0
  private var acceptResults = false
  private var recognitionTask: SFSpeechRecognitionTask?
  private var recognizerLocale = "en-US"
  private var lastConfidence = 0.0
  private var observers: [NSObjectProtocol] = []
  private var loopTask: Task<Void, Never>?
  private var speakGeneration = 0
  private var transcript = RollingTranscript()
  private var lastAnswer = ""
  private var lastLanguage = "en"
  private var lastHandledNorm = ""
  private var lastHandledAt = Date.distantPast
  private(set) var enrolling = false
  var enrollingActive: Bool { enrolling }
  private var taskEnded = false
  private var lastRestart = Date.distantPast
  private var heldForInterruption = false
  private var ignoreAudioUntil = Date.distantPast
  private var liveActivityOn = false

  init() {
    reloadProfileNote()
    if ConversationAssistSettings.load().saveHistory {
      history = AssistHistory.loadStored()
    }
    client.onDiagnostic = { [weak self] line in
      Task { @MainActor in self?.note(line) }
    }
  }

  /// Shortcuts and the lock-screen activity. Shows the consent notice instead of starting when it has not been accepted.
  func startFromShortcut() {
    if isRunning { return }
    if !ConversationAssistSettings.load().consentAccepted {
      showConsent = true
      return
    }
    start()
  }

  func handleAssistURL(_ url: URL) -> Bool {
    guard url.scheme == "glassesai", url.host == "assist" else { return false }
    switch url.path {
    case "/start": startFromShortcut()
    case "/stop": if isRunning { stop(reason: "lock screen") }
    case "/repeat": repeatLast()
    default: break
    }
    return true
  }

  func clearHistory() {
    history = []
    UserDefaults.standard.removeObject(forKey: ConversationAssistKeys.history)
    note("Session history cleared")
  }

  func toggle() {
    if isRunning {
      stop(reason: "you tapped Stop")
      return
    }
    if !ConversationAssistSettings.load().consentAccepted {
      showConsent = true
      return
    }
    start()
  }

  func acceptConsentAndStart() {
    var settings = ConversationAssistSettings.load()
    settings.consentAccepted = true
    settings.save()
    showConsent = false
    start()
  }

  func start() {
    guard !isRunning else { return }
    let key = AppSettings.load().config(for: .xai).apiKey ?? ""
    if key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      phase = .failed
      statusLabel = "Add an xAI key in Settings"
      note(statusLabel)
      return
    }
    AudioCapture.shared.forceReset()
    session += 1
    let token = session
    transcript.clear()
    liveLine = ""
    phase = .listening
    statusLabel = "Starting"
    loopTask?.cancel()
    loopTask = Task { await self.runSession(token: token) }
  }

  func stop(reason: String = "stopped") {
    session += 1
    enrolling = false
    enrollmentTask?.cancel()
    note("Conversation Assist stopped — \(reason)")
    loopTask?.cancel()
    loopTask = nil
    speaker.stop()
    tearDownAudio()
    transcript.clear()
    liveLine = ""
    enrolling = false
    heldForInterruption = false
    phase = .off
    statusLabel = "Off"
    if liveActivityOn {
      AssistLiveActivity.end()
      liveActivityOn = false
    }
    MeetingRuntime.meeting?.resumeOwnMicIfNeeded()
  }

  func repeatLast() {
    guard !lastAnswer.isEmpty else {
      note("Nothing to repeat yet")
      return
    }
    let answer = lastAnswer
    let language = lastLanguage
    Task { await self.play(answer, language: language, chime: ConversationAssistSettings.load().playChime) }
  }

  func enrollVoice() {
    guard !enrolling else { return }
    enrollmentTask?.cancel()
    enrollmentTask = Task { await self.runEnrollment() }
  }

  func resetAudioSettings() {
    var prefs = MeetingPreferences.load()
    prefs.preferredDevice = .automatic
    prefs.save()
    if let data = UserDefaults.standard.data(forKey: ConversationAssistKeys.voiceProfile),
       AudioStartup.isCorruptProfile(data) {
      ConversationAssistSettings.clearVoiceProfile()
    }
    AudioCapture.shared.forceReset()
    appendAudioLog("Reset audio settings. Preferred device is automatic. No sample rate or buffer is forced.")
    if phase == .failed {
      statusLabel = "Audio settings reset. Tap Start."
    }
    reloadProfileNote()
  }

  func scenePhaseDidChange(_ scene: ScenePhase) {
    guard isRunning else { return }
    if scene != .active { BackgroundAudioKeeper.shared.start() }
    let name = scene == .active ? "foreground" : scene == .background ? "background" : "inactive"
    note("App \(name) — Conversation Assist keeps the mic session up")
    if scene == .active, !AudioCapture.shared.isRunning {
      Task { await self.recoverAudio(reason: "returned to the foreground") }
    }
  }

  // MARK: - Session

  private func runSession(token: Int) async {
    do {
      try await Self.requestPermissions()
      guard session == token else { return }
      let settings = AppSettings.load()
      let snap = try AudioRoute.configure(allowPhoneFallback: settings.allowPhoneMic, preferred: MeetingPreferences.load().preferredDevice)
      routeSummary = snap.summary
      BackgroundAudioKeeper.shared.start()
      try await installTapAndStart()
      beginRecognition(locale: "en-US")
      guard session == token, phase != .failed else { return }
      observeRouteChanges()
      updateRouteBanner(snap)
      phase = .listening
      statusLabel = "Listening"
      note("Conversation Assist listening — \(snap.summary). No wake word.")
    MeetingRuntime.meeting?.yieldMic()
      AssistLiveActivity.start(status: "Listening")
      liveActivityOn = true
      Task { await self.prewarm() }
      await monitor(token: token)
    } catch {
      guard session == token else { return }
      let ns = error as NSError
      appendAudioLog(AudioStartup.debugLine(domain: ns.domain, code: ns.code, description: ns.localizedDescription))
      fail(AudioStartup.friendlyMessage(domain: ns.domain, code: ns.code))
    }
  }

  private func monitor(token: Int) async {
    var gate = SilenceGate.listening
    var lastTick = Date()
    var lastText = ""
    var lastChange = Date()
    var taskStarted = Date()
    while !Task.isCancelled, session == token, isRunning {
      try? await Task.sleep(nanoseconds: 200_000_000)
      guard session == token, isRunning else { return }
      let now = Date()
      let dt = now.timeIntervalSince(lastTick)
      lastTick = now

      if enrolling { continue }
      if phase == .thinking || phase == .speaking || now < ignoreAudioUntil { continue }

      let rms = Double(meter.get())
      let next = gate.advanced(rms: rms, dt: dt)
      if next.paused != gate.paused {
        if next.paused { pauseForSilence() } else { resumeFromSilence() }
      }
      gate = next
      if phase == .paused { continue }

      if !AudioCapture.shared.isRunning {
        await recoverAudio(reason: "engine stopped")
        taskStarted = Date()
        lastChange = Date()
        continue
      }

      let text = liveLine
      if text != lastText {
        lastText = text
        lastChange = now
      }
      let idle = now.timeIntervalSince(lastChange)
      if taskEnded, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, idle > 0.4,
         now.timeIntervalSince(lastRestart) > 1 {
        taskEnded = false
        beginRecognition(locale: recognizerLocale)
        taskStarted = now
        continue
      }
      if RecognizerHealth.shouldRestart(taskAge: now.timeIntervalSince(taskStarted), idle: idle) {
        beginRecognition(locale: recognizerLocale)
        taskStarted = now
        continue
      }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if idle >= Endpointing.silence(for: trimmed), !trimmed.isEmpty {
        liveLine = ""
        lastText = ""
        lastChange = now
        taskEnded = false
        await handle(trimmed, confidence: lastConfidence, token: token)
        gate = SilenceGate.listening
        taskStarted = Date()
        guard session == token, isRunning else { return }
      }
    }
  }

  private func handle(_ text: String, confidence: Double, token: Int) async {
    let norm = AssistText.collapsed(text)
    let snap = samples.snapshot()
    samples.clear()
    freezeRecognizer()
    let pitch = PitchEstimate.fundamentalHz(samples: snap.samples, sampleRate: snap.rate)
    MeetingRuntime.note(text: text, pitchHz: pitch)
    let assist = ConversationAssistSettings.load()
    let route = ConversationAssistRouter.route(
      text: text,
      recognizerLocale: recognizerLocale,
      confidence: confidence,
      pitchHz: pitch,
      profile: assist.voiceProfile,
      lastSpokenAnswer: lastAnswer,
      hasContext: !transcript.lines.isEmpty || !exchanges.isEmpty || !MeetingRuntime.recentContext().isEmpty,
      smallTalk: assist.smallTalk,
      speaking: phase == .speaking)

    switch route {
    case .drop:
      beginRecognition(locale: recognizerLocale)
    case .repeatLast:
      if lastAnswer.isEmpty {
        note("Nothing to repeat yet")
        beginRecognition(locale: recognizerLocale)
      } else {
        note("Repeat")
        await play(lastAnswer, language: lastLanguage, chime: assist.playChime)
      }
    case .contextOnly(let speaker):
      transcript.add(speaker: speaker, text: text, now: Date())
      let next = ConversationLocale.next(current: recognizerLocale, text: text)
      beginRecognition(locale: next)
    case .briefReply(let speaker, let language, let line):
      transcript.add(speaker: speaker, text: text, now: Date())
      let spokenLanguage = ReplyLanguageChoice.resolved(preference: assist.replyLanguage, asker: language)
      let lineToSay = spokenLanguage == "en" && language == "es" ? SmallTalk.briefLine(language: "en") : line
      note("Brief reply: \(lineToSay)")
      await deliver(question: text, answer: lineToSay, language: spokenLanguage, chime: assist.playChime, token: token, path: "brief", detectMs: 0, answerMs: 0)
    case .confirm(let speaker, let refine):
      if norm == lastHandledNorm, Date().timeIntervalSince(lastHandledAt) < 25 {
        samples.clear()
        beginRecognition(locale: recognizerLocale)
        return
      }
      transcript.add(speaker: speaker, text: text, now: Date())
      var utterance = text
      if refine, let wav = wav(from: snap.samples, rate: snap.rate) {
        let key = AppSettings.load().config(for: .xai).apiKey ?? ""
        let lang = TranscriptRoute.sttLanguage(text: text, recognizerLocale: recognizerLocale)
        if let better = await GrokSTT.transcribe(
          wav: wav, language: lang, apiKey: key, timeout: ConversationAssistTiming.sttTimeout
        ), !better.text.isEmpty {
          utterance = better.text
          note("Grok STT: \(utterance)")
        }
      }
      guard session == token else { return }
      lastHandledNorm = AssistText.collapsed(utterance)
      lastHandledAt = Date()
      await confirmAndAnswer(utterance, token: token)
    }
  }

  private func confirmAndAnswer(_ utterance: String, token: Int) async {
    phase = .thinking
    statusLabel = "Checking"
    freezeRecognizer()
    let detectStarted = Date()
    let assist = ConversationAssistSettings.load()
    let hint = QuestionHeuristic.evaluate(utterance).language
    let fallback = hint.isEmpty ? (LanguageGuess.detect(utterance) ?? "en") : hint
    do {
      let raw = try await ask(
        system: ConversationAssistPrompt.confirmationSystem,
        user: ConversationAssistPrompt.confirmationUser(
          utterance: utterance, context: transcript.render(), workContext: assist.workContext),
        timeout: ConversationAssistTiming.confirmTimeout,
        search: false)
      guard session == token, !Task.isCancelled else { return }
      switch ConversationAssistPrompt.parseConfirmation(raw, fallbackLanguage: fallback) {
      case .ignore:
        note("Not a question for you: \(utterance)")
        resumeListening(after: utterance)
      case .directed(let language):
        let spokenLanguage = ReplyLanguageChoice.resolved(preference: assist.replyLanguage, asker: language)
        try await answer(utterance, language: spokenLanguage, token: token, detectStarted: detectStarted)
      }
    } catch {
      guard session == token else { return }
      note("Couldn't check that line: \(error.localizedDescription)")
      resumeListening(after: utterance)
    }
  }

  private func answer(_ utterance: String, language: String, token: Int, detectStarted: Date) async throws {
    phase = .thinking
    statusLabel = "Thinking"
    let app = AppSettings.load()
    let assist = ConversationAssistSettings.load()
    let wantsFacts = FreshFacts.needed(utterance)
    var search = wantsFacts && app.searchWeb
    if search {
      let budget = SearchBudgetStore.load()
      if !budget.allowsSearch(on: SearchBudget.dayKey()) {
        search = false
        note("Search paused for today — daily cap reached")
      }
    }
    let system = ConversationAssistPrompt.answerSystem(
      workContext: assist.workContext, language: language, allowSearch: search)
    let user = meetingContext(ConversationAssistPrompt.answerUser(
      question: utterance,
      transcript: transcript.render(),
      recentAnswers: AssistLists.render(exchanges.map { SpokenExchange(question: $0.question, answer: $0.answer) })))
    let detectMs = Int(Date().timeIntervalSince(detectStarted) * 1000)
    let answerStarted = Date()
    if !search {
      do {
        try await streamAnswer(
          utterance: utterance, language: language, system: system, user: user,
          token: token, chime: assist.playChime, detectMs: detectMs, answerStarted: answerStarted)
        return
      } catch {
        note("Stream failed (\(error.localizedDescription)) — asking once")
      }
    }
    let raw = try await ask(
      system: system, user: user,
      timeout: search ? ConversationAssistTiming.searchTimeout : ConversationAssistTiming.answerTimeout,
      search: search)
    guard session == token, !Task.isCancelled else { return }
    let spoken = ConversationAssistPrompt.limitSentences(raw)
    guard !spoken.isEmpty else {
      resumeListening(after: utterance)
      return
    }
    let answerMs = Int(Date().timeIntervalSince(answerStarted) * 1000)
    await deliver(
      question: utterance, answer: spoken, language: language, chime: assist.playChime,
      token: token, path: search ? "search" : "chat", detectMs: detectMs, answerMs: answerMs)
  }

  /// Speaks each finished sentence as it arrives, up to two. The first sentence does not wait for the rest.
  private func streamAnswer(
    utterance: String, language: String, system: String, user: String, token: Int,
    chime: Bool, detectMs: Int, answerStarted: Date
  ) async throws {
    let cfg = try makeFastConfig()
    var stream = SentenceStream()
    var parts: [String] = []
    var answerMs = 0
    var speakMs = 0
    var started = false
    let source = client.askStream(
      config: cfg, systemPrompt: system, question: user, timeout: ConversationAssistTiming.answerTimeout)
    do {
      for try await delta in source {
        guard session == token, !Task.isCancelled else { return }
        let ready = stream.append(delta)
        for sentence in ready {
          if parts.isEmpty { answerMs = Int(Date().timeIntervalSince(answerStarted) * 1000) }
          if !started {
            started = true
            await beginSpeak(chime: chime)
          }
          let spoke = Date()
          await speakChunk(sentence, language: language)
          if parts.isEmpty { speakMs = Int(Date().timeIntervalSince(spoke) * 1000) }
          parts.append(sentence)
        }
      }
    } catch {
      guard parts.isEmpty else {
        let spoken = parts.joined(separator: " ")
        remember(question: utterance, answer: spoken, language: language, path: "stream", detectMs: detectMs, answerMs: answerMs, speakMs: speakMs)
        await endSpeak(after: spoken)
        return
      }
      throw error
    }
    if let tail = stream.finish(), parts.count < 2 {
      guard session == token else { return }
      if parts.isEmpty { answerMs = Int(Date().timeIntervalSince(answerStarted) * 1000) }
      if !started { await beginSpeak(chime: chime); started = true }
      let spoke = Date()
      await speakChunk(tail, language: language)
      if parts.isEmpty { speakMs = Int(Date().timeIntervalSince(spoke) * 1000) }
      parts.append(tail)
    }
    let spoken = parts.joined(separator: " ")
    guard !spoken.isEmpty else { throw ChatClientError.network("empty stream") }
    remember(question: utterance, answer: spoken, language: language, path: "stream", detectMs: detectMs, answerMs: answerMs, speakMs: speakMs)
    await endSpeak(after: spoken)
  }

  private func ask(system: String, user: String, timeout: TimeInterval, search: Bool) async throws -> String {
    let app = AppSettings.load()
    var cfg = app.config(for: .xai)
    let savedModel = cfg.model
    cfg.model = ConversationAssistModel.model(configured: savedModel)
    cfg.reasoningEffort = ConversationAssistModel.reasoning(configured: cfg.reasoningEffort)
    do {
      return try await askOnce(cfg: cfg, system: system, user: user, timeout: timeout, search: search, app: app)
    } catch ChatClientError.http(let status, _) where status == 404 && cfg.model != savedModel {
      note("\(cfg.model) isn't on this key — trying \(savedModel)")
      cfg.model = savedModel
      return try await askOnce(cfg: cfg, system: system, user: user, timeout: timeout, search: search, app: app)
    }
  }

  private func askOnce(
    cfg: ProviderConfig, system: String, user: String, timeout: TimeInterval, search: Bool, app: AppSettings
  ) async throws -> String {
    if search {
      let tools = SearchTools.tools(
        timeZoneID: TimeZone.current.identifier,
        countryCode: Locale.current.region?.identifier)
      let result = try await client.askWithSearch(
        config: cfg, systemPrompt: system, history: [], question: user,
        imageJPEG: nil, imageDetail: "low", tools: tools,
        timeout: timeout, maxTurns: 1, allowCapacityRetry: false)
      if result.usage.usedSearch {
        let budget = SearchBudgetStore.load()
        SearchBudgetStore.save(budget.recording(result.usage, on: SearchBudget.dayKey()))
        note("Searched: \(result.usage.summary)")
      }
      return result.text
    }
    return try await client.ask(
      config: cfg, systemPrompt: system, history: [], question: user,
      imageJPEG: nil, imageDetail: "low", timeout: timeout, allowCapacityRetry: false)
  }

  private func meetingContext(_ prompt: String) -> String {
    let meeting = MeetingRuntime.recentContext()
    guard !meeting.isEmpty else { return prompt }
    return prompt + "\n\nMeeting so far:\n" + meeting
  }

  private func makeFastConfig() throws -> ProviderConfig {
    let app = AppSettings.load()
    var cfg = app.config(for: .xai)
    let saved = cfg.model
    cfg.model = ConversationAssistModel.model(configured: saved)
    cfg.reasoningEffort = ConversationAssistModel.reasoning(configured: cfg.reasoningEffort)
    if cfg.apiKey?.isEmpty != false { throw ChatClientError.missingKey(.xai) }
    return cfg
  }

  private func deliver(
    question: String, answer: String, language: String, chime: Bool, token: Int,
    path: String, detectMs: Int, answerMs: Int
  ) async {
    guard session == token || !isRunning else { return }
    let spoke = Date()
    await play(answer, language: language, chime: chime)
    let speakMs = Int(Date().timeIntervalSince(spoke) * 1000)
    remember(question: question, answer: answer, language: language, path: path, detectMs: detectMs, answerMs: answerMs, speakMs: speakMs)
  }

  private func remember(question: String, answer: String, language: String, path: String, detectMs: Int, answerMs: Int, speakMs: Int) {
    exchanges = AssistLists.tail(exchanges + [Exchange(question: question, answer: answer)], max: 5)
    lastAnswer = answer
    lastLanguage = language
    transcript.add(speaker: "suggested", text: answer, now: Date())
    let entry = AssistHistoryEntry(question: question, answer: answer, language: language, at: Date())
    history = AssistHistory.appended(history, entry)
    if ConversationAssistSettings.load().saveHistory {
      AssistHistory.saveStored(history)
    }
    timings = AssistTimings.appended(timings, AssistTiming(
      question: question, detectMs: detectMs, answerMs: answerMs, speakMs: speakMs, path: path))
    note("Whisper (\(path) \(detectMs)/\(answerMs)/\(speakMs) ms): \(answer)")
    AssistLiveActivity.update(status: "Listening", lastAnswer: answer)
  }

  private func beginSpeak(chime: Bool) async {
    speakGeneration += 1
    let allow = AppSettings.load().allowPhoneMic
    if isRunning {
      phase = .speaking
      statusLabel = "Speaking"
      freezeRecognizer()
    } else if let snap = try? AudioRoute.configure(allowPhoneFallback: allow) {
      routeSummary = snap.summary
      updateRouteBanner(snap)
    }
    _ = AudioRoute.prepareForPlayback(allowPhoneFallback: allow)
    if chime {
      let volume = Float(ConversationAssistSettings.load().volume)
      Earcon.playAssist(volume: volume)
      try? await Task.sleep(nanoseconds: 160_000_000)
    }
  }

  private func speakChunk(_ text: String, language: String) async {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    var app = AppSettings.load()
    if app.config(for: .xai).apiKey?.isEmpty == false { app.voiceEngine = .grok }
    let volume = Float(ConversationAssistSettings.load().volume)
    await speaker.speak(trimmed, settings: app, xaiAPIKey: app.config(for: .xai).apiKey, languageCode: language, volume: volume)
  }

  private func endSpeak(after text: String) async {
    ignoreAudioUntil = Date().addingTimeInterval(0.7)
    if isRunning {
      resumeListening(after: text)
      AssistLiveActivity.update(status: "Listening", lastAnswer: lastAnswer)
    } else {
      AudioRoute.deactivate()
    }
  }

  private func play(_ text: String, language: String, chime: Bool) async {
    var stream = SentenceStream()
    var parts = stream.append(text)
    if let tail = stream.finish() { parts.append(tail) }
    guard !parts.isEmpty else { return }
    await beginSpeak(chime: chime)
    for part in parts {
      await speakChunk(part, language: language)
    }
    await endSpeak(after: parts.joined(separator: " "))
  }

  private func resumeListening(after text: String) {
    guard isRunning else { return }
    let next = ConversationLocale.next(current: recognizerLocale, text: text)
    phase = .listening
    statusLabel = "Listening"
    beginRecognition(locale: next)
  }

  private func pauseForSilence() {
    guard phase == .listening else { return }
    freezeRecognizer()
    samples.clear()
    liveLine = ""
    phase = .paused
    statusLabel = "Paused — quiet"
    note("Paused while it's quiet")
  }

  private func resumeFromSilence() {
    guard phase == .paused, !heldForInterruption else { return }
    phase = .listening
    statusLabel = "Listening"
    note("Speech again — listening")
    beginRecognition(locale: recognizerLocale)
  }

  private func appendAudioLog(_ line: String) {
    audioLog.insert(line, at: 0)
    if audioLog.count > 30 { audioLog.removeLast(audioLog.count - 30) }
    note(line)
  }

  private func runEnrollment() async {
    resumeAssistAfterEnroll = isRunning && phase != .failed
    enrolling = true
    enrollmentProgress = 0
    enrollmentMessage = EnrollmentCue.prompt(voiced: 0)
    statusLabel = enrollmentMessage
    freezeRecognizer()
    samples.clear()
    appendAudioLog("Enrollment started. \(resumeAssistAfterEnroll ? "Conversation Assist capture is paused." : "Starting the microphone for enrollment.")")
    if !resumeAssistAfterEnroll || !AudioCapture.shared.isRunning {
      do {
        let meter = self.meter
        let samples = self.samples
        try await AudioCapture.shared.start(
          owner: .enrollment,
          allowPhone: AppSettings.load().allowPhoneMic,
          preferred: MeetingPreferences.load().preferredDevice,
          onPCM: { floats, rate in
            meter.set(Self.rms(floats))
            samples.setRate(rate)
            samples.append(floats)
          },
          onSpeech: { _ in },
          log: { line in Task { @MainActor in self.appendAudioLog(line) } }
        )
      } catch {
        let ns = error as NSError
        appendAudioLog(AudioStartup.debugLine(domain: ns.domain, code: ns.code, description: ns.localizedDescription))
        enrollmentMessage = AudioStartup.friendlyMessage(domain: ns.domain, code: ns.code)
        statusLabel = enrollmentMessage
        enrolling = false
        return
      }
    }
    var progress = EnrollmentSession()
    var seen = 0
    while !Task.isCancelled && enrolling {
      try? await Task.sleep(nanoseconds: 200_000_000)
      guard enrolling else { return }
      let snap = samples.snapshot()
      let rate = snap.rate > 1 ? snap.rate : 16_000
      let phaseResult: EnrollmentSession.Phase
      if snap.samples.count > seen {
        let chunk = Array(snap.samples[seen..<snap.samples.count])
        seen = snap.samples.count
        phaseResult = progress.advance(
          dt: Double(chunk.count) / rate,
          rms: Double(Self.rms(chunk)),
          pitchHz: PitchEstimate.fundamentalHz(samples: chunk, sampleRate: rate))
      } else {
        phaseResult = progress.advance(dt: 0.2, rms: 0, pitchHz: nil)
      }
      if applyEnrollment(phaseResult) { break }
    }
  }

  private func applyEnrollment(_ phaseResult: EnrollmentSession.Phase) -> Bool {
    switch phaseResult {
    case .collecting(let voiced, let fraction):
      enrollmentProgress = fraction
      enrollmentMessage = "\(EnrollmentCue.prompt(voiced: voiced)) \(Int(voiced.rounded()))s of \(Int(EnrollmentCue.minVoiced))s"
      statusLabel = enrollmentMessage
      return false
    case .success(let profile):
      var settings = ConversationAssistSettings.load()
      settings.voiceProfile = profile
      settings.save()
      reloadProfileNote()
      enrollmentProgress = 1
      enrollmentMessage = String(format: "Voice enrolled, %.0f Hz, %d%% confidence.", profile.meanPitchHz, Int((profile.confidence * 100).rounded()))
      statusLabel = enrollmentMessage
      appendAudioLog(enrollmentMessage + " The recording was discarded.")
      finishEnrollmentCapture()
      return true
    case .failed(let reason):
      enrollmentMessage = reason.message
      statusLabel = reason.message
      appendAudioLog(reason.message)
      finishEnrollmentCapture()
      return true
    }
  }

  private func finishEnrollmentCapture() {
    let resume = resumeAssistAfterEnroll
    enrolling = false
    resumeAssistAfterEnroll = false
    if resume && isRunning {
      phase = .listening
      beginRecognition(locale: recognizerLocale)
    } else {
      AudioCapture.shared.stop(owner: .enrollment)
    }
  }

  func reloadProfileNote() {
    if let profile = ConversationAssistSettings.load().voiceProfile {
      enrollmentNote = String(format: "Voice enrolled, about %.0f Hz, confidence %d%%. Your own speech is skipped when the pitch matches.", profile.meanPitchHz, Int((profile.confidence * 100).rounded()))
    } else {
      enrollmentNote = "Voice profile not enrolled — pitch match is off until you enroll. Echoes of the last whisper are still ignored."
    }
  }

  private func fail(_ message: String) {
    note(message)
    tearDownAudio()
    transcript.clear()
    liveLine = ""
    phase = .failed
    statusLabel = message
    if liveActivityOn {
      AssistLiveActivity.end()
      liveActivityOn = false
    }
    MeetingRuntime.meeting?.resumeOwnMicIfNeeded()
  }

  private func note(_ text: String) {
    log.insert(LogLine(text: text), at: 0)
    if log.count > 20 { log.removeLast(log.count - 20) }
  }

  // MARK: - Speech

  private static func requestPermissions() async throws {
    let speech = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
      SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
    }
    guard speech == .authorized else { throw AssistListenError.speechDenied }
    let mic = await AVAudioApplication.requestRecordPermission()
    guard mic else { throw AssistListenError.micDenied }
  }

  private func beginRecognition(locale: String) {
    if enrolling { return }
    samples.clear()
    freezeRecognizer()
    guard isRunning else { return }
    guard let made = makeRecognizer(preferred: locale) else {
      fail("No English or Spanish speech recognizer is available on this iPhone.")
      return
    }
    let rec = made.0
    recognizerLocale = made.1
    generation += 1
    let gen = generation
    acceptResults = true
    taskEnded = false
    lastRestart = Date()
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    req.taskHint = .dictation
    req.addsPunctuation = true
    if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
    req.contextualStrings = [
      "Jorge", "what", "where", "when", "why", "how", "who",
      "qué", "cómo", "cuándo", "dónde", "por qué", "cuánto", "cuál", "quién",
    ]
    requestBox.set(req)
    recognitionTask = rec.recognitionTask(with: req) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString
      let segments = result?.bestTranscription.segments ?? []
      let confidence = segments.isEmpty ? 0 : Double(segments.map(\.confidence).reduce(0, +)) / Double(segments.count)
      let ended = error != nil || (result?.isFinal ?? false)
      Task { @MainActor in
        self?.onResult(text: text, confidence: confidence, ended: ended, generation: gen)
      }
    }
    let whereName = ListeningLanguage.languageName(recognizerLocale)
    if whereName != statusDetailLanguage {
      statusDetailLanguage = whereName
      note("Recognizer: \(whereName)\(rec.supportsOnDeviceRecognition ? " on-device" : "")")
    }
  }

  private var statusDetailLanguage = ""

  private func onResult(text: String?, confidence: Double, ended: Bool, generation gen: Int) {
    guard acceptResults, gen == generation, isRunning, phase != .speaking, Date() >= ignoreAudioUntil else { return }
    if let text, !text.isEmpty {
      liveLine = text
      if confidence > 0 { lastConfidence = confidence }
    }
    if ended { taskEnded = true }
  }

  private func freezeRecognizer() {
    acceptResults = false
    generation += 1
    recognitionTask?.cancel()
    recognitionTask = nil
    requestBox.set(nil)
  }

  private func makeRecognizer(preferred: String) -> (SFSpeechRecognizer, String)? {
    let order = preferred.hasPrefix("es") ? [preferred, "es-MX", "en-US"] : [preferred, "en-US", "es-MX"]
    var seen = Set<String>()
    for id in order where seen.insert(id).inserted {
      if let rec = SFSpeechRecognizer(locale: Locale(identifier: id)), rec.isAvailable {
        return (rec, id)
      }
    }
    return nil
  }

  // MARK: - Audio. Samples never leave this process.

  private func installTapAndStart() async throws {
    let meter = self.meter
    let samples = self.samples
    let box = self.requestBox
    try await AudioCapture.shared.start(
      owner: .assist,
      allowPhone: AppSettings.load().allowPhoneMic,
      preferred: MeetingPreferences.load().preferredDevice,
      onPCM: { floats, rate in
        meter.set(Self.rms(floats))
        samples.setRate(rate)
        samples.append(floats)
      },
      onSpeech: { buffer in box.append(buffer) },
      log: { line in Task { @MainActor in self.appendAudioLog(line) } }
    )
  }

  private func updateRouteBanner(_ snap: AudioRoute.Snapshot? = nil) {
    let current = snap ?? AudioRoute.snapshot()
    routeSummary = current.summary
    let label = AudioDeviceClassifier.classify(portName: current.inputPortName, portType: current.inputType)
    routeBanner = AudioDeviceClassifier.banner(
      active: current.inputPortName.isEmpty ? nil : label,
      preferred: MeetingPreferences.load().preferredDevice,
      allowPhoneFallback: AppSettings.load().allowPhoneMic)
  }

  private func prewarm() async {
    let app = AppSettings.load()
    let cfg = app.config(for: .xai)
    guard let key = cfg.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return }
    var base = cfg.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    while base.hasSuffix("/") { base.removeLast() }
    if let url = URL(string: base + "/models") {
      var req = URLRequest(url: url, timeoutInterval: 4)
      req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
      _ = try? await URLSession.shared.data(for: req)
    }
    _ = await GrokTTS.synthesize(
      text: "Ok.", voice: GrokVoice.resolved(app.grokVoiceID),
      speed: GrokTTS.clampedSpeed(app.grokSpeechSpeed), language: "en", apiKey: key)
  }

  private func apply(_ event: AudioRecovery.Event) async {
    switch AudioRecovery.action(for: event) {
    case .hold:
      heldForInterruption = true
      freezeRecognizer()
      if !enrolling { samples.clear() }
      liveLine = ""
      if isRunning {
        phase = .paused
        statusLabel = "Paused — call or other audio"
      }
      note("Paused for an audio interruption")
      AssistLiveActivity.update(status: statusLabel, lastAnswer: lastAnswer)
    case .resume:
      heldForInterruption = false
      await recoverAudio(reason: "interruption ended")
      if phase == .paused { resumeFromSilence() }
    case .reassert:
      await recoverAudio(reason: "audio route")
    }
  }

  private func recoverAudio(reason: String) async {
    guard isRunning else { return }
    let allow = AppSettings.load().allowPhoneMic
    guard let snap = try? AudioRoute.reassert(allowPhoneFallback: allow, reason: reason) else {
      updateRouteBanner()
      return
    }
    updateRouteBanner(snap)
    BackgroundAudioKeeper.shared.start()
    if enrolling { return }
    if !AudioCapture.shared.isRunning {
      do { try await installTapAndStart() } catch {
        let ns = error as NSError
        appendAudioLog(AudioStartup.debugLine(domain: ns.domain, code: ns.code, description: ns.localizedDescription))
        note(AudioStartup.friendlyMessage(domain: ns.domain, code: ns.code))
        return
      }
    }
    if phase == .listening {
      beginRecognition(locale: recognizerLocale)
    }
  }

  private func observeRouteChanges() {
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()
    let token = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in await self?.apply(.routeChanged) }
    }
    let interruption = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] note in
      let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
      let kind = AVAudioSession.InterruptionType(rawValue: raw)
      let optionRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
      let options = AVAudioSession.InterruptionOptions(rawValue: optionRaw)
      Task { @MainActor in
        if kind == .began {
          await self?.apply(.interruptionBegan)
        } else if kind == .ended {
          await self?.apply(.interruptionEnded(shouldResume: options.contains(.shouldResume)))
        }
      }
    }
    let reset = NotificationCenter.default.addObserver(
      forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in await self?.apply(.mediaReset) }
    }
    observers.append(contentsOf: [token, interruption, reset])
  }

  private func tearDownAudio() {
    freezeRecognizer()
    if !enrolling { samples.clear() }
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()
    AudioCapture.shared.stop(owner: .assist)
    AudioCapture.shared.stop(owner: .enrollment)
    BackgroundAudioKeeper.shared.stop()
    AudioRoute.deactivate()
    statusDetailLanguage = ""
  }

  private func wav(from floats: [Float], rate: Double) -> Data? {
    let sampleRate = Int(rate.rounded())
    guard sampleRate > 0 else { return nil }
    let seconds = Double(floats.count) / Double(sampleRate)
    guard seconds >= GrokTranscription.minDuration, seconds <= 15 else { return nil }
    let pcm = floats.map { sample -> Int16 in
      let clipped = max(-1, min(1, sample))
      return Int16(clipped * Float(Int16.max))
    }
    return WaveFile.pcm16(samples: pcm, sampleRate: sampleRate)
  }

  nonisolated private static func rms(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    var sum: Float = 0
    for value in samples { sum += value * value }
    return (sum / Float(samples.count)).squareRoot()
  }

}

private enum AssistListenError: LocalizedError {
  case speechDenied, micDenied, noAudioInput
  var errorDescription: String? {
    switch self {
    case .speechDenied: return "Speech recognition isn't allowed. Enable it for Glasses AI in Settings."
    case .micDenied: return "The microphone isn't allowed. Enable it for Glasses AI in Settings."
    case .noAudioInput: return "No microphone is available yet. Connect the glasses, or allow the phone mic in Settings."
    }
  }
}

/// Mic energy. Touched from the audio thread and the main actor.
private final class LevelMeter: @unchecked Sendable {
  private let lock = NSLock()
  private var rms: Float = 0
  func set(_ value: Float) { lock.lock(); rms = value; lock.unlock() }
  func get() -> Float { lock.lock(); defer { lock.unlock() }; return rms }
}

/// Recent PCM for pitch and an optional Grok STT clip. Cleared after every utterance. Never written out.
private final class UtteranceBuffer: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [Float] = []
  private var rate: Double = 16_000
  private let cap = 16_000 * 12

  func setRate(_ rate: Double) { lock.lock(); self.rate = rate; lock.unlock() }

  func append(_ floats: [Float]) {
    guard !floats.isEmpty else { return }
    lock.lock()
    samples.append(contentsOf: floats)
    if samples.count > cap { samples.removeFirst(samples.count - cap) }
    lock.unlock()
  }

  func snapshot() -> (samples: [Float], rate: Double) {
    lock.lock(); defer { lock.unlock() }
    return (samples, rate)
  }

  func clear() { lock.lock(); samples.removeAll(keepingCapacity: true); lock.unlock() }
}

private final class SpeechRequestBox: @unchecked Sendable {
  private let lock = NSLock()
  private var request: SFSpeechAudioBufferRecognitionRequest?
  func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
    lock.lock(); self.request = request; lock.unlock()
  }
  func append(_ buffer: AVAudioPCMBuffer) {
    lock.lock(); let request = request; lock.unlock()
    request?.append(buffer)
  }
}
