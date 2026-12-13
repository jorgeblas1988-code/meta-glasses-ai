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

  var isRunning: Bool {
    switch phase {
    case .off, .failed: return false
    default: return true
    }
  }

  private let engine = AVAudioEngine()
  private let speaker = Speaker()
  private let client = ChatClient()
  private let meter = LevelMeter()
  private let samples = UtteranceBuffer()
  private let requestBox = SpeechRequestBox()

  private var session = 0
  private var generation = 0
  private var acceptResults = false
  private var recognitionTask: SFSpeechRecognitionTask?
  private var recognizerLocale = "en-US"
  private var lastConfidence = 0.0
  private var tapInstalled = false
  private var tapConverter: AVAudioConverter?
  private var tapTargetFormat: AVAudioFormat?
  private var observers: [NSObjectProtocol] = []
  private var loopTask: Task<Void, Never>?
  private var speakGeneration = 0
  private var transcript = RollingTranscript()
  private var lastAnswer = ""
  private var lastLanguage = "en"
  private var lastHandledNorm = ""
  private var lastHandledAt = Date.distantPast
  private var enrolling = false
  private var enrollmentStarted = Date.distantPast
  private var taskEnded = false
  private var lastRestart = Date.distantPast

  init() {
    reloadProfileNote()
    client.onDiagnostic = { [weak self] line in
      Task { @MainActor in self?.note(line) }
    }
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
    note("Conversation Assist stopped — \(reason)")
    loopTask?.cancel()
    loopTask = nil
    speaker.stop()
    tearDownAudio()
    transcript.clear()
    liveLine = ""
    enrolling = false
    phase = .off
    statusLabel = "Off"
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
    guard isRunning, !enrolling else { return }
    enrolling = true
    enrollmentStarted = Date()
    samples.clear()
    statusLabel = "Learning your voice — speak for a few seconds"
    note("Voice enrollment started. Audio is not saved.")
  }

  func scenePhaseDidChange(_ scene: ScenePhase) {
    guard isRunning else { return }
    if scene != .active { BackgroundAudioKeeper.shared.start() }
    let name = scene == .active ? "foreground" : scene == .background ? "background" : "inactive"
    note("App \(name) — Conversation Assist keeps the mic session up")
    if scene == .active, !engine.isRunning {
      Task { await self.recoverAudio(reason: "returned to the foreground") }
    }
  }

  // MARK: - Session

  private func runSession(token: Int) async {
    do {
      try await Self.requestPermissions()
      guard session == token else { return }
      let settings = AppSettings.load()
      let snap = try AudioRoute.configure(allowPhoneFallback: settings.allowPhoneMic)
      routeSummary = snap.summary
      BackgroundAudioKeeper.shared.start()
      try installTapAndStart()
      beginRecognition(locale: "en-US")
      guard session == token, phase != .failed else { return }
      observeRouteChanges()
      phase = .listening
      statusLabel = "Listening"
      note("Conversation Assist listening — \(snap.summary). No wake word.")
      await monitor(token: token)
    } catch {
      guard session == token else { return }
      fail(error.localizedDescription)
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

      if enrolling {
        if now.timeIntervalSince(enrollmentStarted) >= 4.2 { finishEnrollment() }
        continue
      }
      if phase == .thinking || phase == .speaking { continue }

      let rms = Double(meter.get())
      let next = gate.advanced(rms: rms, dt: dt)
      if next.paused != gate.paused {
        if next.paused { pauseForSilence() } else { resumeFromSilence() }
      }
      gate = next
      if phase == .paused { continue }

      if !engine.isRunning {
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
      if now.timeIntervalSince(taskStarted) > ConversationAssistTiming.recognizerRestart, idle > 1.5 {
        beginRecognition(locale: recognizerLocale)
        taskStarted = now
        continue
      }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if idle >= ConversationAssistTiming.utteranceSilence, !trimmed.isEmpty {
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
    let assist = ConversationAssistSettings.load()
    let route = ConversationAssistRouter.route(
      text: text,
      recognizerLocale: recognizerLocale,
      confidence: confidence,
      pitchHz: pitch,
      profile: assist.voiceProfile,
      lastSpokenAnswer: lastAnswer)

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
        try await answer(utterance, language: language, token: token)
      }
    } catch {
      guard session == token else { return }
      note("Couldn't check that line: \(error.localizedDescription)")
      resumeListening(after: utterance)
    }
  }

  private func answer(_ utterance: String, language: String, token: Int) async throws {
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
    let user = ConversationAssistPrompt.answerUser(
      question: utterance,
      transcript: transcript.render(),
      recentAnswers: AssistLists.render(exchanges.map { SpokenExchange(question: $0.question, answer: $0.answer) }))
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
    exchanges = AssistLists.tail(exchanges + [Exchange(question: utterance, answer: spoken)], max: 5)
    lastAnswer = spoken
    lastLanguage = language
    transcript.add(speaker: "suggested", text: spoken, now: Date())
    note("Whisper: \(spoken)")
    await play(spoken, language: language, chime: assist.playChime)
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

  private func play(_ text: String, language: String, chime: Bool) async {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    speakGeneration += 1
    let gen = speakGeneration
    let wasRunning = isRunning
    let token = session
    if wasRunning {
      phase = .speaking
      statusLabel = "Speaking"
      freezeRecognizer()
    } else {
      let allow = AppSettings.load().allowPhoneMic
      if let snap = try? AudioRoute.configure(allowPhoneFallback: allow) { routeSummary = snap.summary }
    }
    var app = AppSettings.load()
    if app.config(for: .xai).apiKey?.isEmpty == false { app.voiceEngine = .grok }
    let volume = Float(ConversationAssistSettings.load().volume)
    _ = AudioRoute.prepareForPlayback(allowPhoneFallback: app.allowPhoneMic)
    if chime {
      Earcon.playAssist(volume: volume)
      try? await Task.sleep(nanoseconds: 160_000_000)
    }
    guard gen == speakGeneration else { return }
    let key = app.config(for: .xai).apiKey
    await speaker.speak(trimmed, settings: app, xaiAPIKey: key, languageCode: language, volume: volume)
    guard gen == speakGeneration else { return }
    if wasRunning, session == token, isRunning {
      resumeListening(after: trimmed)
    } else if !isRunning {
      AudioRoute.deactivate()
    }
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
    guard phase == .paused else { return }
    phase = .listening
    statusLabel = "Listening"
    note("Speech again — listening")
    beginRecognition(locale: recognizerLocale)
  }

  private func finishEnrollment() {
    enrolling = false
    let snap = samples.snapshot()
    samples.clear()
    let readings = PitchEstimate.readings(samples: snap.samples, sampleRate: snap.rate)
    if let profile = PitchEstimate.profile(from: readings) {
      var settings = ConversationAssistSettings.load()
      settings.voiceProfile = profile
      settings.save()
      reloadProfileNote()
      note(String(format: "Voice enrolled, pitch about %.0f Hz. The audio was discarded.", profile.meanPitchHz))
    } else {
      note("Couldn't hear a clear voice. Try again closer to the glasses mic.")
    }
    if isRunning {
      phase = .listening
      statusLabel = "Listening"
      beginRecognition(locale: recognizerLocale)
    }
  }

  func reloadProfileNote() {
    if let profile = ConversationAssistSettings.load().voiceProfile {
      enrollmentNote = String(format: "Voice enrolled, about %.0f Hz. Your own speech is skipped when the pitch matches.", profile.meanPitchHz)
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
    guard acceptResults, gen == generation, isRunning else { return }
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

  private func installTapAndStart() throws {
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else { throw AssistListenError.noAudioInput }
    if tapInstalled {
      input.removeTap(onBus: 0)
      tapInstalled = false
    }
    let targetRate = max(16_000, format.sampleRate)
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false)
    tapTargetFormat = target
    if let target, abs(format.sampleRate - target.sampleRate) > 1 || format.channelCount != 1 {
      tapConverter = AVAudioConverter(from: format, to: target)
    } else {
      tapConverter = nil
    }
    samples.setRate(target?.sampleRate ?? format.sampleRate)
    let meter = self.meter
    let samples = self.samples
    let box = self.requestBox
    let converter = tapConverter
    let targetFmt = tapTargetFormat
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      let audio: AVAudioPCMBuffer
      if let converter, let targetFmt, let converted = Self.convert(buffer, with: converter, to: targetFmt) {
        audio = converted
      } else {
        audio = buffer
      }
      let floats = Self.floats(from: audio)
      meter.set(Self.rms(floats))
      samples.append(floats)
      box.append(audio)
    }
    tapInstalled = true
    engine.prepare()
    try engine.start()
  }

  private func recoverAudio(reason: String) async {
    guard isRunning else { return }
    let allow = AppSettings.load().allowPhoneMic
    guard let snap = try? AudioRoute.reassert(allowPhoneFallback: allow, reason: reason) else { return }
    routeSummary = snap.summary
    BackgroundAudioKeeper.shared.start()
    if !engine.isRunning {
      do { try installTapAndStart() } catch {
        note("Mic didn't come back: \(error.localizedDescription)")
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
      Task { @MainActor in await self?.recoverAudio(reason: "route change") }
    }
    observers.append(token)
  }

  private func tearDownAudio() {
    freezeRecognizer()
    samples.clear()
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()
    if tapInstalled {
      engine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    if engine.isRunning { engine.stop() }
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

  private static func rms(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    var sum: Float = 0
    for value in samples { sum += value * value }
    return (sum / Float(samples.count)).squareRoot()
  }

  private static func floats(from buffer: AVAudioPCMBuffer) -> [Float] {
    let n = Int(buffer.frameLength)
    guard n > 0 else { return [] }
    if let ch = buffer.floatChannelData {
      return Array(UnsafeBufferPointer(start: ch[0], count: n))
    }
    if let ch = buffer.int16ChannelData {
      let ptr = ch[0]
      return (0..<n).map { Float(ptr[$0]) / Float(Int16.max) }
    }
    return []
  }

  private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
    let ratio = format.sampleRate / buffer.format.sampleRate
    let frames = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up) + 16)
    guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
    var supplied = false
    var err: NSError?
    let status = converter.convert(to: out, error: &err) { _, outStatus in
      if supplied {
        outStatus.pointee = .noDataNow
        return nil
      }
      supplied = true
      outStatus.pointee = .haveData
      return buffer
    }
    if status == .error { return nil }
    return out.frameLength > 0 ? out : nil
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
