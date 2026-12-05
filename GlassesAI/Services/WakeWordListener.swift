import AVFoundation
import Speech

/// Always-on wake-word + question capture using Apple's on-device Speech framework.
///
/// Audio comes from AVAudioEngine's input node (which AudioRoute points at the glasses' HFP mic).
/// A rolling SFSpeechRecognitionTask transcribes continuously; every partial transcript is searched
/// for the wake phrase. Once heard, everything said after the phrase is the question; the question
/// ends after `silenceTimeout` seconds without the transcript changing.
///
/// SFSpeechRecognizer tasks die after ~1 minute, so the task is silently restarted while idle.
///
/// English + Spanish mode uses ONE recognizer at a time (iPhones can't run two). Wake listening is
/// en-US and accepts “Hey Jarvis” / “Oye Jarvis” (and “Hey JB” as a backup). After wake, the question
/// recognizer is switched to es-MX for “Oye …” or kept on en-US for “Hey …”. English is never dropped.
@MainActor
final class WakeWordListener: ObservableObject {
  enum Phase: Equatable { case stopped, listening, awake, handoff }
  enum ListenMode: Equatable { case wakeWord, utterance }

  struct Config {
    var wakePhrase: String
    var startPhrases: [String] = []
    var localeID: String
    var silenceTimeout: TimeInterval
    var requireOnDevice: Bool
    var allowPhoneFallback: Bool
    var mode: ListenMode = .wakeWord
    var requireWakePhrase: Bool = true
    /// Trained Apple-mishearing names for the current custom phrase (e.g. “Elsie”, “Kelsey”).
    var learnedNames: [String] = []
  }

  enum ListenerError: LocalizedError {
    case micDenied, speechDenied, recognizerUnavailable(String), invalidWakePhrase, noAudioInput
    var errorDescription: String? {
      switch self {
      case .micDenied: return "Microphone access is off. Enable it in iOS Settings > GlassesAI."
      case .speechDenied: return "Speech Recognition access is off. Enable it in iOS Settings > GlassesAI."
      case .recognizerUnavailable(let l): return "Speech recognition isn't available for \(l) right now."
      case .invalidWakePhrase: return "The wake phrase is empty."
      case .noAudioInput: return "No usable audio input was found."
      }
    }
  }

  @Published private(set) var phase: Phase = .stopped
  @Published private(set) var liveTranscript = ""
  @Published private(set) var routeSummary = ""
  @Published private(set) var usingOnDevice = false
  /// e.g. "English on-device, Spanish on-device" — which recognizers are running and where.
  @Published private(set) var recognizerSummary = ""

  var onWake: (() -> Void)?
  var onWakeCancelled: (() -> Void)?
  var onQuestion: ((String) -> Void)?
  var onProblem: ((String) -> Void)?
  /// Shown in the status line, e.g. when the Spanish recognizer could not start. nil clears it.
  var onNotice: ((String?) -> Void)?
  /// One-line "why did listening change" messages for the activity log (recognizer, error code, timings).
  var onDiagnostic: ((String) -> Void)?

  // Audio-thread-safe handoff of buffers to whichever requests are current (one per recognizer).
  private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [SFSpeechAudioBufferRecognitionRequest] = []
    func set(_ r: [SFSpeechAudioBufferRecognitionRequest]) { lock.lock(); requests = r; lock.unlock() }
    func append(_ b: AVAudioPCMBuffer) { lock.lock(); let rs = requests; lock.unlock(); for r in rs { r.append(b) } }
  }

  /// One recognizer (one language) and the latest thing it heard.
  private final class Slot {
    let localeID: String
    let recognizer: SFSpeechRecognizer
    let onDevice: Bool
    var task: SFSpeechRecognitionTask?
    var text = ""
    var confidence = 0.0
    var startedAt = Date()
    var ended = false
    var quickFailures = 0
    var hardErrors: [Date] = []
    var disabled = false
    init(localeID: String, recognizer: SFSpeechRecognizer, onDevice: Bool) {
      self.localeID = localeID; self.recognizer = recognizer; self.onDevice = onDevice
    }
    var languageCode: String { ListeningLanguage.languageCode(of: localeID) }
  }

  private let engine = AVAudioEngine()
  private let box = RequestBox()
  private let questionAudio = QuestionAudio()
  private var tapConverter: AVAudioConverter?
  private var tapTargetFormat: AVAudioFormat?
  private var lastNearMissLog = ""
  private var lastWakeOpener: WakeOpener = .english
  private var lastWakeMatchedAs = ""
  private var slots: [Slot] = []
  private var primaryLocaleID = "en-US"
  private var restartPending = false
  private var matcher = WakeWordMatcher(phrase: "")
  private var config: Config?
  private var generation = 0
  private var monitor: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []

  private var taskStartedAt = Date()
  private var lastChange = Date()
  private var awakeSince = Date()
  private var currentQuestion = ""
  private var recentErrors: [Date] = []

  // After the wake phrase
  private var sourceLocale: String?          // which recognizer the question text currently comes from
  private var awakeRestarts = 0
  private var awakeRestartPending = false
  private var wakeConsumed = false           // wake phrase already heard; new tasks won't repeat it

  // Shared audio tap bookkeeping (the engine and tap are NOT torn down by recognizer restarts)
  private var tapSampleRate = 0.0
  private var tapChannels: AVAudioChannelCount = 0
  private var rebuildAttempts = 0
  private var rebuildPending = false

  /// Scene is inactive or background (phone locked or app off-screen).
  private var sceneIsInactive = false
  private var lastPartialAt = Date.distantPast
  private var lastHeartbeatAt = Date.distantPast
  private var burst = SpeechBurstTracker()
  private var lastWakeSpotSent: Date?
  private var wakeSpotTimes: [Date] = []
  private var wakeSpotInFlight = false
  private var unmatchedOpenerAt: Date?
  private var unmatchedOpenerText = ""
  private var unmatchedOpenerLogged = ""

  /// Grok STT for a short background clip. Returns the transcript, or nil. Wired by the coordinator.
  var transcribeBackgroundClip: ((Data, Double) async -> String?)?

  var engineIsRunning: Bool { engine.isRunning }
  /// Negative if no partial has arrived this session.
  var secondsSincePartial: TimeInterval {
    lastPartialAt == .distantPast ? -1 : Date().timeIntervalSince(lastPartialAt)
  }

  private func diag(_ text: String) { onDiagnostic?(text) }

  /// Called from the assistant when the scene moves to/from the foreground.
  /// The audio session, engine and tap are left running; we never tear them down here.
  func setSceneInactive(_ inactive: Bool, label: String) {
    let changed = sceneIsInactive != inactive
    sceneIsInactive = inactive
    if inactive {
      BackgroundAudioKeeper.shared.start()
    } else {
      BackgroundAudioKeeper.shared.stop()
    }
    guard changed, phase != .stopped else { return }
    let partial: String
    if secondsSincePartial < 0 {
      partial = "no Apple partials yet"
    } else {
      let snippet = liveTranscript.isEmpty ? "empty" : "“\(liveTranscript.prefix(60))”"
      partial = String(format: "last Apple partial %.1f s ago (%@)", secondsSincePartial, snippet)
    }
    diag("App \(label) — engine \(engine.isRunning ? "running" : "STOPPED"), mic \(Int(tapSampleRate)) Hz, task age \(Int(Date().timeIntervalSince(taskStartedAt))) s, \(partial). Session stays playAndRecord; listening is not torn down.")
  }

  // MARK: - Permissions

  static func requestPermissions() async throws {
    let speechStatus = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
      SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
    }
    guard speechStatus == .authorized else { throw ListenerError.speechDenied }
    let micOK = await AVAudioApplication.requestRecordPermission()
    guard micOK else { throw ListenerError.micDenied }
  }

  // MARK: - Start / stop

  func start(config: Config) async throws {
    guard phase == .stopped else { return }
    try await Self.requestPermissions()

    let m = WakeWordMatcher(phrase: config.wakePhrase)
    if config.requireWakePhrase {
      guard m.isValid else { throw ListenerError.invalidWakePhrase }
    }

    // ONE recognizer only. Bilingual wake listening is always en-US; we may switch after the wake phrase.
    let wakeID = WakeDetection.wakeLocaleID(settingsLocaleID: config.localeID)
    var built: [Slot] = []
    var notice: String?
    if let rec = SFSpeechRecognizer(locale: Locale(identifier: wakeID)), rec.isAvailable {
      built.append(Slot(localeID: wakeID, recognizer: rec, onDevice: rec.supportsOnDeviceRecognition && config.requireOnDevice))
    } else if ListeningLanguage.isBilingual(config.localeID),
              let rec = SFSpeechRecognizer(locale: Locale(identifier: "es-MX")), rec.isAvailable {
      built.append(Slot(localeID: "es-MX", recognizer: rec, onDevice: rec.supportsOnDeviceRecognition && config.requireOnDevice))
      notice = "The English recognizer isn't available — listening in Spanish only."
    }
    guard !built.isEmpty else {
      throw ListenerError.recognizerUnavailable(ListeningLanguage.languageName(wakeID))
    }
    primaryLocaleID = built[0].localeID

    let snap = try AudioRoute.configure(allowPhoneFallback: config.allowPhoneFallback)
    routeSummary = snap.summary

    self.config = config
    self.matcher = m
    self.slots = built
    recentErrors = []
    updateSummary()
    onNotice?(notice)

    try installTapAndStart()
    awakeRestarts = 0
    wakeConsumed = false
    sourceLocale = nil
    lastPartialAt = Date.distantPast
    lastHeartbeatAt = Date.distantPast
    burst.reset()
    wakeSpotInFlight = false
    unmatchedOpenerAt = nil
    unmatchedOpenerText = ""
    unmatchedOpenerLogged = ""

    resetCapture()
    beginRecognitionTask()
    phase = .listening
    startMonitor()
    observeAudioNotifications()
    questionAudio.reset(sampleRate: tapSampleRate)
    diag("Listening started (one recognizer: \(recognizerSummary)) • mic \(Int(tapSampleRate)) Hz • \(routeSummary)")
  }

  /// (Re)installs the single shared mic tap and starts the engine. HFP is often 8 kHz; we upsample to 16 kHz
  /// mono for Apple's recognizer and keep a native-rate WAV of the question for Grok STT.
  private func installTapAndStart() throws {
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else { throw ListenerError.noAudioInput }
    input.removeTap(onBus: 0)
    tapSampleRate = format.sampleRate
    tapChannels = format.channelCount
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: max(16_000, format.sampleRate), channels: 1, interleaved: false)
    tapTargetFormat = target
    if let target, abs(format.sampleRate - target.sampleRate) > 1 || format.channelCount != 1 {
      tapConverter = AVAudioConverter(from: format, to: target)
      diag("Mic format: \(Int(format.sampleRate)) Hz, \(format.channelCount) ch — upsampling to 16 kHz mono for the recognizer")
    } else {
      tapConverter = nil
      diag("Mic format: \(Int(format.sampleRate)) Hz, \(format.channelCount) ch")
    }
    let box = self.box
    let recorder = self.questionAudio
    let converter = tapConverter
    let targetFmt = tapTargetFormat
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      recorder.append(buffer)
      if let converter, let targetFmt {
        if let out = Self.convert(buffer, with: converter, to: targetFmt) { box.append(out) }
      } else {
        box.append(buffer)
      }
    }
    questionAudio.reset(sampleRate: format.sampleRate)
    engine.prepare()
    try engine.start()
  }

  private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
    let ratio = format.sampleRate / buffer.format.sampleRate
    let frames = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up) + 16)
    guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
    var err: NSError?
    var supplied = false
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

  /// WAV of the question (includes a few seconds of pre-roll so the wake phrase is in the clip). Nil if too short.
  func takeQuestionAudio() -> (data: Data, duration: Double)? { questionAudio.takeWAV() }

  private var activeSlots: [Slot] { slots.filter { !$0.disabled } }

  private func updateSummary() {
    let act = activeSlots
    usingOnDevice = !act.isEmpty && act.allSatisfy { $0.onDevice }
    recognizerSummary = act
      .map { "\(ListeningLanguage.languageName($0.localeID)) \($0.onDevice ? "on-device" : "server")" }
      .joined(separator: ", ")
  }

  /// `reason` goes to the activity log (every stop has one).
  func stop(reason: String = "stopped by the app") {
    if phase != .stopped { diag("Listening stopped — \(reason) (was \(phase == .awake ? "awake" : phase == .handoff ? "handing off" : "listening"))") }
    monitor?.cancel(); monitor = nil
    generation += 1
    cancelTasks()
    box.set([])
    BackgroundAudioKeeper.shared.stop()
    if engine.isRunning { engine.stop() }
    engine.inputNode.removeTap(onBus: 0)
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()
    phase = .stopped
    liveTranscript = ""
    currentQuestion = ""
    restartPending = false
  }

  private func cancelTasks() {
    for slot in slots { slot.task?.cancel(); slot.task = nil }
  }

  /// Switch between wake-word and continuous-utterance (punch list) listening without tearing down the engine.
  func setMode(_ mode: ListenMode) {
    guard phase != .stopped else { return }
    config?.mode = mode
    resetCapture()
    phase = .listening
    beginRecognitionTask()
  }

  var currentMode: ListenMode { config?.mode ?? .wakeWord }

  /// The in-progress utterance (after the wake phrase when one is required), or the live transcript.
  var partialUtterance: String {
    let q = currentQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
    if !q.isEmpty { return q }
    return liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - Recognition task

  private func resetCapture() {
    wakeConsumed = false
    sourceLocale = nil
    awakeRestartPending = false
    currentQuestion = ""
    liveTranscript = ""
    lastChange = Date()
  }

  private func beginRecognitionTask() {
    guard let cfg = config else { return }
    cancelTasks()
    generation += 1
    let gen = generation
    restartPending = false

    var requests: [SFSpeechAudioBufferRecognitionRequest] = []
    for (index, slot) in slots.enumerated() where !slot.disabled {
      let req = SFSpeechAudioBufferRecognitionRequest()
      req.shouldReportPartialResults = true
      req.taskHint = .dictation
      req.addsPunctuation = false
      req.contextualStrings = contextualStrings(for: slot, config: cfg)
      // Prefer on-device per language when that language supports it; otherwise Apple's server.
      if cfg.requireOnDevice && slot.recognizer.supportsOnDeviceRecognition {
        req.requiresOnDeviceRecognition = true
      }
      slot.text = ""
      slot.confidence = 0
      slot.ended = false
      slot.startedAt = Date()
      requests.append(req)
      slot.task = slot.recognizer.recognitionTask(with: req) { [weak self] result, error in
        let text = result?.bestTranscription.formattedString
        let segments = result?.bestTranscription.segments ?? []
        let confidence = segments.isEmpty ? 0 : Double(segments.map(\.confidence).reduce(0, +)) / Double(segments.count)
        let isFinal = result?.isFinal ?? false
        let failed = error != nil
        let ns = error as NSError?
        let errDomain = ns?.domain
        let errCode = ns?.code
        Task { @MainActor [weak self] in
          self?.handleRecognition(slot: index, text: text, confidence: confidence, isFinal: isFinal, failed: failed,
                                  errorDomain: errDomain, errorCode: errCode, generation: gen)
        }
      }
    }
    box.set(requests)
    taskStartedAt = Date()
  }

  private func contextualStrings(for slot: Slot, config cfg: Config) -> [String] {
    var context = WakeVariants.contextualStrings(for: cfg.wakePhrase, learnedNames: cfg.learnedNames) + [
      "Jarvis", "Hey Jarvis", "Oye Jarvis", "Hey Jervis", "Hey Jarvas",
      "hey jay bee", "hey JV", "hey J B", "JB", "jay bee", "Hey JB", "Oye JB", "Hey Judy",
      "punch list", "controller", "station", "work order",
    ] + cfg.startPhrases
    if cfg.mode == .utterance {
      context += ["undo", "delete last", "stop punch list", "add issue"]
    }
    if slot.languageCode == "es" {
      context += ["oye Jarvis", "oye JB", "ey JB", "hey JB", "jota be", "agregar problema", "añadir problema", "nuevo problema",
                  "listo", "terminado", "cancelar", "deshacer", "controlador", "estación", "dile a JB"]
    }
    return context.filter { !$0.isEmpty }
  }

  private func restartTaskIfNeeded() {
    guard phase == .listening else { return }
    resetCapture()
    beginRecognitionTask()
  }

  private func handleRecognition(slot index: Int, text: String?, confidence: Double, isFinal: Bool, failed: Bool,
                                 errorDomain: String?, errorCode: Int?, generation gen: Int) {
    guard gen == generation, phase != .stopped, phase != .handoff, slots.indices.contains(index) else { return }
    let slot = slots[index]
    guard !slot.disabled else { return }

    if let text, !text.isEmpty {
      slot.text = text
      slot.confidence = confidence
      slot.quickFailures = 0
      lastPartialAt = Date()
      refreshTranscript()
    }

    guard isFinal || failed else { return }
    slot.ended = true
    let ageOfTask = Date().timeIntervalSince(slot.startedAt)
    let what = failed ? "error \(RecognizerErrorPolicy.describe(domain: errorDomain, code: errorCode))" : "final result"
    let lang = ListeningLanguage.languageName(slot.localeID)
    diag("\(lang) recognizer ended (\(what)) after \(String(format: "%.1f", ageOfTask)) s while \(phase == .awake ? "awake" : "listening")" +
         (slot.text.isEmpty ? ", heard nothing" : ", last text “\(slot.text.prefix(60))”"))

    if failed {
      let benign = RecognizerErrorPolicy.isBenign(domain: errorDomain, code: errorCode)
      let now = Date()
      if !benign {
        slot.hardErrors = slot.hardErrors.filter { now.timeIntervalSince($0) < RecognizerErrorPolicy.window } + [now]
      }
      // A recognizer that dies right away without hearing anything is probably not allowed to run
      // (iOS limits concurrent recognizers) — after two quick failures drop it for this session.
      if slot.text.isEmpty, ageOfTask < 1.5 {
        slot.quickFailures += 1
        if slot.quickFailures >= 2, activeSlots.count > 1 { dropSlot(slot, reason: "failed to start twice"); afterDrop(); return }
      }
      // Dual mode: a recognizer that keeps erroring at runtime is dropped; the other one carries on.
      if RecognizerErrorPolicy.shouldDrop(hardErrorsInWindow: slot.hardErrors.count, activeRecognizers: activeSlots.count) {
        dropSlot(slot, reason: "\(slot.hardErrors.count) errors in \(Int(RecognizerErrorPolicy.window)) s")
        afterDrop()
        return
      }
    }

    if phase == .awake {
      handleSlotEndedWhileAwake(slot)
      return
    }

    if failed {
      let now = Date()
      recentErrors = recentErrors.filter { now.timeIntervalSince($0) < 10 } + [now]
      if recentErrors.count > 6 * max(1, activeSlots.count) {
        if activeSlots.count > 1, let worst = activeSlots.max(by: { $0.hardErrors.count < $1.hardErrors.count }) {
          // Never stop listening while one language still works.
          dropSlot(worst, reason: "recognition kept failing")
          recentErrors = []
          afterDrop()
          return
        }
        diag("Giving up: speech recognition failed \(recentErrors.count) times in 10 s (last \(RecognizerErrorPolicy.describe(domain: errorDomain, code: errorCode)))")
        onProblem?("Speech recognition keeps failing (\(RecognizerErrorPolicy.describe(domain: errorDomain, code: errorCode))). Check the Speech Recognition permission and try again.")
        return
      }
    }
    // Normal ~1 minute rollover or "no speech detected": start fresh tasks (for all recognizers together).
    scheduleRestart()
  }

  private func afterDrop() {
    if phase == .listening { scheduleRestart() }
    else if phase == .awake { scheduleAwakeRestart(reason: "a recognizer was dropped") }
  }

  /// A recognizer ended after the wake phrase. Only the recognizer the question comes from matters.
  private func handleSlotEndedWhileAwake(_ slot: Slot) {
    let running = activeSlots.filter { !$0.ended }.map(\.localeID)
    let action = AwakePolicy.slotEnded(ended: slot.localeID, source: sourceLocale, running: running,
                                       questionEmpty: currentQuestion.isEmpty)
    switch action {
    case .ignoreNonSource:
      diag("Ignored: \(ListeningLanguage.languageName(slot.localeID)) is not the question source (\(sourceLocale.map(ListeningLanguage.languageName) ?? "none")); still listening")
    case .switchSource(let to):
      sourceLocale = to
      diag("Question source \(ListeningLanguage.languageName(slot.localeID)) ended with no words; switched to \(ListeningLanguage.languageName(to)), still listening")
    case .useQuestion:
      finishQuestion(reason: "\(ListeningLanguage.languageName(slot.localeID)) recognizer ended with a question")
    case .noneLeft:
      let age = Date().timeIntervalSince(awakeSince)
      let decision = AwakePolicy.allEnded(age: age, questionEmpty: currentQuestion.isEmpty, restartsUsed: awakeRestarts,
                                          silenceTimeout: config?.silenceTimeout ?? 1.8)
      switch decision {
      case .useQuestion: finishQuestion(reason: "all recognizers ended with a question")
      case .restartRecognizers: scheduleAwakeRestart(reason: "all recognizers ended \(String(format: "%.1f", age)) s after the wake phrase")
      case .cancel(let why): cancelAwake(reason: why)
      }
    }
  }

  /// Restarts the recognizers but stays awake: the engine, the tap and the wake state are untouched.
  private func scheduleAwakeRestart(reason: String) {
    guard !awakeRestartPending else { return }
    awakeRestartPending = true
    awakeRestarts += 1
    diag("Restarting recognizers while awake (\(awakeRestarts)/\(AwakePolicy.maxAwakeRestarts)): \(reason)")
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 250_000_000)
      self.awakeRestartPending = false
      guard self.phase == .awake else { return }
      self.wakeConsumed = true
      self.lastChange = Date()
      self.beginRecognitionTask()
    }
  }

  private func scheduleRestart() {
    guard !restartPending else { return }
    restartPending = true
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 300_000_000)
      self.restartPending = false
      self.restartTaskIfNeeded()
    }
  }

  private func dropSlot(_ slot: Slot, reason: String) {
    // English (the wake / primary recognizer) is never dropped — restart it instead.
    if slot.localeID == primaryLocaleID || activeSlots.count <= 1 {
      diag("Not dropping the \(ListeningLanguage.languageName(slot.localeID)) recognizer (\(reason)) — it's the primary; restarting it")
      slot.disabled = false
      slot.ended = false
      if phase == .awake { scheduleAwakeRestart(reason: "primary recognizer ended (\(reason))") }
      else { scheduleRestart() }
      return
    }
    slot.disabled = true
    slot.task?.cancel(); slot.task = nil
    updateSummary()
    diag("Dropped \(ListeningLanguage.languageName(slot.localeID)) recognizer (\(reason))")
    if let kept = activeSlots.first {
      if sourceLocale == slot.localeID { sourceLocale = kept.localeID }
      onNotice?(ListeningLanguage.fallbackNotice(dropped: slot.localeID, kept: kept.localeID))
    }
  }

  /// Rebuilds `liveTranscript` and feeds the wake/question logic from every recognizer's latest text.
  private func refreshTranscript() {
    let candidates = activeSlots.map { TranscriptCandidate(localeID: $0.localeID, text: $0.text, confidence: $0.confidence) }
    guard let chosen = pickTranscript(candidates) else { return }
    if chosen.text != liveTranscript { lastChange = Date() }
    liveTranscript = chosen.text
    process(candidates: candidates)
  }

  private func pickTranscript(_ candidates: [TranscriptCandidate]) -> TranscriptCandidate? {
    let constrained = config.map { ListeningLanguage.isBilingual($0.localeID) } ?? false
    return TranscriptPicker.pick(candidates) { LanguageDetector.detect($0, constrainedToEnglishSpanish: constrained) }
  }

  private func process(candidates: [TranscriptCandidate]) {
    guard let cfg = config else { return }

    /// The wake phrase counts if it was heard by ANY recognizer; the question is then the best
    /// remainder among the recognizers that heard it.
    func wakeRemainder() -> (matched: Bool, text: String, locale: String?, hit: WakeHit?) {
      let configured = cfg.wakePhrase
      var hit: WakeHit?
      let matchedCands: [TranscriptCandidate] = candidates.compactMap { c in
        guard let m = WakeDetection.lastMatch(in: c.text, configuredPhrase: configured, learnedNames: cfg.learnedNames) else { return nil }
        if hit == nil || m.wordIndexAfter >= hit!.wordIndexAfter { hit = m }
        return TranscriptCandidate(localeID: c.localeID, text: m.remainder, confidence: c.confidence)
      }
      if hit == nil, phase == .listening, cfg.requireWakePhrase {
        logNearMiss(in: candidates.map(\.text).joined(separator: " "), configured: configured)
      }
      guard !matchedCands.isEmpty, let hit else { return (false, "", nil, nil) }
      let picked = pickTranscript(matchedCands)
      return (true, picked?.text ?? hit.remainder, picked?.localeID ?? matchedCands.first?.localeID, hit)
    }
    func wholePick() -> TranscriptCandidate? {
      pickTranscript(candidates).map {
        TranscriptCandidate(localeID: $0.localeID, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines), confidence: $0.confidence)
      }
    }
    func wholeText() -> String { wholePick()?.text ?? "" }

    // After the wake phrase was heard, restarted recognizers won't repeat it: everything they hear is the question
    // (a repeated wake phrase is still stripped).
    if phase == .awake && wakeConsumed {
      let w = wakeRemainder()
      if w.matched {
        sourceLocale = w.locale ?? sourceLocale
        applyCapture(text: w.text, announceWake: false, hit: w.hit)
      } else if let whole = wholePick(), !whole.text.isEmpty {
        sourceLocale = whole.localeID
        applyCapture(text: whole.text, announceWake: false, hit: nil)
      }
      return
    }

    if cfg.mode == .utterance && !cfg.requireWakePhrase {
      guard let whole = wholePick(), !whole.text.isEmpty else { return }
      sourceLocale = whole.localeID
      applyCapture(text: whole.text, announceWake: true, hit: nil)
      return
    }

    if cfg.requireWakePhrase {
      let w = wakeRemainder()
      if w.matched {
        sourceLocale = w.locale
        applyCapture(text: w.text, announceWake: true, hit: w.hit)
      }
      return
    }

    // Wake phrase not required, normal Q&A: a wake phrase (if said) is stripped, otherwise the whole utterance is the question.
    if cfg.mode == .wakeWord {
      let w = wakeRemainder()
      if w.matched { sourceLocale = w.locale; applyCapture(text: w.text, announceWake: true, hit: w.hit); return }
      guard let whole = wholePick(), !whole.text.isEmpty else { return }
      sourceLocale = whole.localeID
      applyCapture(text: whole.text, announceWake: true, hit: nil)
    }
  }

  private func logNearMiss(in transcript: String, configured: String) {
    noteUnmatchedOpener(transcript)
    let check = WakeDetection.wakeCheck(in: transcript, configuredPhrase: configured)
    if check.openerHeard {
      let line = "Wake check: \(check.logText)"
      if line != lastNearMissLog {
        lastNearMissLog = line
        diag(line)
      }
      return
    }
    guard let miss = WakeDetection.nearMiss(in: transcript, configuredPhrase: configured) else { return }
    if miss.logText == lastNearMissLog { return }
    lastNearMissLog = miss.logText
    diag("Almost-wake: \(miss.logText)")
  }

  private func applyCapture(text: String, announceWake: Bool, hit: WakeHit?) {
    switch phase {
    case .listening:
      unmatchedOpenerAt = nil
      unmatchedOpenerText = ""
      phase = .awake
      awakeSince = Date()
      lastChange = Date()
      currentQuestion = text
      awakeRestarts = 0
      awakeRestartPending = false
      wakeConsumed = false
      lastWakeOpener = hit?.opener ?? .english
      lastWakeMatchedAs = hit?.matchedAs ?? ""
      questionAudio.markWake()
      let heard = sourceLocale.map(ListeningLanguage.languageName) ?? "?"
      let how = hit.map { "matched “\($0.matchedAs)” as \($0.against), \($0.opener.rawValue) opener" } ?? "wake"
      diag("Wake phrase heard by the \(heard) recognizer (\(how))" + (text.isEmpty ? " (no words after it yet)" : ", already heard: “\(text.prefix(60))”"))
      if announceWake { onWake?() }
      if let cfg = config {
        let qLocale = WakeDetection.questionLocaleID(settingsLocaleID: cfg.localeID, opener: lastWakeOpener)
        if qLocale != slots.first?.localeID {
          switchRecognizer(to: qLocale, reason: "opener is \(lastWakeOpener.rawValue)")
        }
      }
    case .awake:
      let kept = QuestionQuality.prefer(current: currentQuestion, incoming: text)
      if kept != currentQuestion {
        currentQuestion = kept
        lastChange = Date()
      } else if text != currentQuestion, text.count < currentQuestion.count {
        diag("Kept the longer question (“\(currentQuestion.prefix(60))”) instead of a shorter partial (“\(text.prefix(40))”)")
      }
    default:
      break
    }
  }

  /// Swap the single running recognizer to a new locale (e.g. en-US → es-MX after “Oye Jarvis”). Engine and tap stay up.
  private func switchRecognizer(to localeID: String, reason: String) {
    if slots.first?.localeID == localeID { return }
    guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeID)), rec.isAvailable else {
      diag("Couldn't switch to \(ListeningLanguage.languageName(localeID)) (\(reason)) — staying on \(slots.first.map { ListeningLanguage.languageName($0.localeID) } ?? "?")")
      return
    }
    let onDevice = rec.supportsOnDeviceRecognition && (config?.requireOnDevice ?? true)
    cancelTasks()
    slots = [Slot(localeID: localeID, recognizer: rec, onDevice: onDevice)]
    updateSummary()
    wakeConsumed = true
    lastChange = Date()
    beginRecognitionTask()
    diag("Switched to the \(ListeningLanguage.languageName(localeID)) recognizer — \(reason)")
  }

  // MARK: - Silence monitor

  private func startMonitor() {
    monitor?.cancel()
    monitor = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 150_000_000)
        self?.tick()
      }
    }
  }

  private func tick() {
    guard let cfg = config else { return }
    let now = Date()
    switch phase {
    case .listening:
      maybeUnmatchedOpenerSTT(now: now)
      if sceneIsInactive {
        maybeBackgroundHeartbeat(now: now)
        maybeBackgroundWakeSpot(now: now)
        // Do not start a fresh SFSpeechRecognitionTask on a timer while locked —
        // new tasks often fail or return nothing from the background. Keep the
        // current one until it ends on its own; handleRecognition will restart it.
        break
      }
      // Roll the recogniser over every ~50 s, but only while nobody is mid-sentence.
      if now.timeIntervalSince(taskStartedAt) > 50, now.timeIntervalSince(lastChange) > 1.5 {
        diag("Recognizer rollover after \(Int(now.timeIntervalSince(taskStartedAt))) s (Apple's ~1 minute limit) — restarting, still listening")
        restartTaskIfNeeded()
      }
    case .awake:
      if sceneIsInactive {
        maybeBackgroundHeartbeat(now: now)
        maybeBackgroundWakeSpot(now: now)
      }
      let decision = AwakePolicy.tick(
        age: now.timeIntervalSince(awakeSince),
        quiet: now.timeIntervalSince(lastChange),
        questionEmpty: currentQuestion.isEmpty,
        silenceTimeout: cfg.silenceTimeout,
        nearTaskLimit: now.timeIntervalSince(taskStartedAt) > 55)
      switch decision {
      case .wait: break
      case .finish(let why): finishQuestion(reason: why)
      case .cancel(let why): cancelAwake(reason: why)   // only said the wake phrase, then nothing
      }
    default:
      break
    }
  }

  private func finishQuestion(reason: String) {
    guard phase == .awake else { return }
    let q = currentQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
    diag("Question ended: \(reason) → “\(q.prefix(80))”")
    phase = .handoff
    onQuestion?(q)
  }

  private func cancelAwake(reason: String) {
    guard phase == .awake else { return }
    diag("Wake cancelled: \(reason)")
    phase = .listening
    onWakeCancelled?()
    restartTaskIfNeeded()
  }

  // MARK: - Lock screen / background

  private func noteUnmatchedOpener(_ transcript: String) {
    guard phase == .listening, config?.requireWakePhrase == true else { return }
    if let name = UnmatchedOpenerPolicy.followingName(in: transcript) {
      if unmatchedOpenerAt == nil {
        diag("Unmatched opener “\(name)” after hey/oye — if nothing wakes in \(String(format: "%.1f", UnmatchedOpenerPolicy.wait)) s, Grok STT will try the clip")
      }
      // Restart the wait while Apple is still extending the utterance so we send after ~1.5 s of no wake.
      unmatchedOpenerAt = Date()
      unmatchedOpenerText = transcript
    }
  }

  private func maybeUnmatchedOpenerSTT(now: Date) {
    guard phase == .listening, let started = unmatchedOpenerAt else { return }
    guard now.timeIntervalSince(started) >= UnmatchedOpenerPolicy.wait else { return }
    let text = unmatchedOpenerText
    unmatchedOpenerAt = nil
    let name = UnmatchedOpenerPolicy.followingName(in: text) ?? text
    sendWakeSpotClip(reason: "unmatched opener “\(name)” waited \(String(format: "%.1f", UnmatchedOpenerPolicy.wait)) s without a wake", now: now)
  }

  /// Shared by the unmatched-opener timer (foreground or locked) and the background VAD path.
  private func sendWakeSpotClip(reason: String, now: Date) {
    guard phase == .listening || phase == .awake else {
      diag("Grok STT wake-spot skipped — not listening (" + reason + ")")
      return
    }
    guard let transcribe = transcribeBackgroundClip else {
      diag("Grok STT wake-spot skipped — no transcriber wired (" + reason + ")")
      return
    }
    guard !wakeSpotInFlight else {
      diag("Grok STT wake-spot skipped — already in flight (" + reason + ")")
      return
    }
    guard let clip = questionAudio.peekRecentWAV(maxSeconds: BackgroundWakePolicy.maxClip) else {
      diag("Grok STT wake-spot skipped — no audio clip (" + reason + ")")
      return
    }
    wakeSpotTimes = wakeSpotTimes.filter { now.timeIntervalSince($0) < 60 }
    if let why = BackgroundWakePolicy.skipReason(
      clipDuration: clip.duration,
      usedToday: STTBudgetStore.load().rolled(to: STTBudget.dayKey()).wakeSpotSeconds,
      clipsInLastMinute: wakeSpotTimes.count,
      lastSent: lastWakeSpotSent,
      now: now
    ) {
      diag("Grok STT wake-spot skipped — " + why + " (" + reason + ")")
      return
    }
    wakeSpotInFlight = true
    lastWakeSpotSent = now
    wakeSpotTimes.append(now)
    diag(String(format: "Grok STT wake-spot — sending %.1f s (%@)", clip.duration, reason))
    let duration = clip.duration
    Task { @MainActor [weak self] in
      defer { self?.wakeSpotInFlight = false }
      guard let self else { return }
      let text = await transcribe(clip.data, duration)
      guard let text, !text.isEmpty else {
        self.diag("Grok STT wake-spot returned no text (" + reason + ")")
        return
      }
      let configured = self.config?.wakePhrase ?? ""
      let learned = self.config?.learnedNames ?? []
      if self.phase == .awake {
        let stripped = WakeDetection.strip(text, configuredPhrase: configured, learnedNames: learned)
        let use = stripped.isEmpty ? text : stripped
        self.diag("Grok STT wake-spot (question): “\(use.prefix(80))”")
        if !use.isEmpty {
          self.applyCapture(text: use, announceWake: false, hit: nil)
          if !QuestionQuality.isTooShort(use) {
            self.finishQuestion(reason: "Grok STT after a speech burst")
          }
        }
        return
      }
      guard self.phase == .listening else {
        self.diag("Grok STT wake-spot ignored — no longer listening")
        return
      }
      if let hit = WakeDetection.lastMatch(in: text, configuredPhrase: configured, learnedNames: learned) {
        self.diag("Grok STT wake-spot heard “\(text.prefix(80))” — wake “\(hit.matchedAs)” as \(hit.against)")
        self.sourceLocale = self.slots.first?.localeID
        self.applyCapture(text: hit.remainder, announceWake: true, hit: hit)
      } else {
        let check = WakeDetection.wakeCheck(in: text, configuredPhrase: configured)
        self.diag("Grok STT wake-spot: “\(text.prefix(80))” — no wake. \(check.logText)")
      }
    }
  }

  private func maybeBackgroundHeartbeat(now: Date) {
    guard now.timeIntervalSince(lastHeartbeatAt) >= BackgroundWakePolicy.heartbeat else { return }
    lastHeartbeatAt = now
    let partial: String
    if secondsSincePartial < 0 {
      partial = "no Apple partials this session"
    } else {
      let snippet = liveTranscript.isEmpty ? "empty" : "“\(liveTranscript.prefix(50))”"
      partial = String(format: "last Apple partial %.1f s ago (%@)", secondsSincePartial, snippet)
    }
    diag("Background heartbeat — engine \(engine.isRunning ? "running" : "STOPPED"), \(partial), still listening for “\(config?.wakePhrase ?? "")”")
  }

  private func maybeBackgroundWakeSpot(now: Date) {
    let rms = questionAudio.recentRMS(window: 0.2)
    let step = burst.advance(isSpeech: SpeechVAD.isSpeech(rms), dt: 0.15)
    guard step == .complete else { return }
    let speechFor = burst.speechFor
    burst.reset()
    sendWakeSpotClip(reason: String(format: "background speech burst %.1f s", speechFor), now: now)
  }

  // MARK: - Interruptions & route changes

  private func observeAudioNotifications() {
    let nc = NotificationCenter.default
    let session = AVAudioSession.sharedInstance()
    observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
      guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
      Task { @MainActor in self?.handleInterruption(type) }
    })
    // The engine stops itself when the input hardware/format changes (e.g. the glasses switch Bluetooth profiles
    // when the camera stream starts). Without this the tap goes silent and every recognizer ends with "no speech".
    observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.rebuildEngine(reason: "audio engine configuration changed") }
    })
    observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
      guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
            let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
      Task { @MainActor in self?.handleRouteChange(reason) }
    })
  }

  private func handleInterruption(_ type: AVAudioSession.InterruptionType) {
    switch type {
    case .began:
      diag("Audio interruption began (phone call, Siri, alarm or another app took the audio) — pausing; the app resumes when it ends")
      cancelTasks()
      if engine.isRunning { engine.pause() }
    case .ended:
      // The assistant coordinator resumes listening after it has saved any in-progress
      // punch-list item and spoken the "Back on" cue. Do not auto-restart here.
      diag("Audio interruption ended")
    @unknown default: break
    }
  }

  private static func describe(_ reason: AVAudioSession.RouteChangeReason) -> String {
    switch reason {
    case .newDeviceAvailable: return "new device"
    case .oldDeviceUnavailable: return "device removed"
    case .categoryChange: return "category change"
    case .override: return "override"
    case .wakeFromSleep: return "wake from sleep"
    case .noSuitableRouteForCategory: return "no suitable route"
    case .routeConfigurationChange: return "configuration change"
    default: return "other (\(reason.rawValue))"
    }
  }

  private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason) {
    let snap = AudioRoute.snapshot()
    diag("Audio route change: \(Self.describe(reason)) — \(snap.summary)")
    guard phase == .listening || phase == .awake else { return }
    switch reason {
    case .newDeviceAvailable, .oldDeviceUnavailable:
      diag("Audio route changed (\(reason == .newDeviceAvailable ? "new device" : "device removed")) while \(phase == .awake ? "awake" : "listening"): \(snap.summary)")
      rebuildEngine(reason: "audio route changed")
    default:
      routeSummary = snap.summary
    }
  }

  /// Re-checks the shared mic tap after a route / engine change. If the engine is still running with the
  /// same input format nothing is touched. Otherwise the tap is reinstalled and the recognizers restarted —
  /// keeping the current phase (a question in progress stays in progress). Failures are retried a few
  /// times before listening is given up.
  private func rebuildEngine(reason: String) {
    guard phase == .listening || phase == .awake, let cfg = config, !rebuildPending else { return }
    let current = engine.inputNode.outputFormat(forBus: 0)
    if engine.isRunning, current.sampleRate == tapSampleRate, current.channelCount == tapChannels {
      routeSummary = AudioRoute.snapshot().summary
      diag("\(reason): engine still running at \(Int(tapSampleRate)) Hz, left untouched")
      return
    }
    rebuildPending = true
    // Let the route settle first (Bluetooth profile switches take a moment).
    let delay: UInt64 = rebuildAttempts == 0 ? 300_000_000 : UInt64(min(rebuildAttempts, 3)) * 700_000_000
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: delay)
      self.rebuildPending = false
      guard self.phase == .listening || self.phase == .awake else { return }
      if self.engine.isRunning { self.engine.stop() }
      self.engine.inputNode.removeTap(onBus: 0)
      do {
        let snap = try AudioRoute.configure(allowPhoneFallback: cfg.allowPhoneFallback)
        self.routeSummary = snap.summary
        try self.installTapAndStart()
        self.rebuildAttempts = 0
        self.diag("\(reason): mic restarted at \(Int(self.tapSampleRate)) Hz (\(snap.summary)); phase kept (\(self.phase == .awake ? "awake" : "listening"))")
        // New audio format → new recognition requests. Keep the question in progress.
        if self.phase == .awake {
          self.wakeConsumed = true
          self.lastChange = Date()
          self.beginRecognitionTask()
        } else {
          self.restartTaskIfNeeded()
        }
      } catch {
        self.rebuildAttempts += 1
        self.diag("\(reason): mic restart failed (attempt \(self.rebuildAttempts)/4): \(error.localizedDescription)")
        if self.rebuildAttempts < 4 {
          self.rebuildEngine(reason: reason)
        } else {
          self.rebuildAttempts = 0
          self.onProblem?(error.localizedDescription)
        }
      }
    }
  }
}
