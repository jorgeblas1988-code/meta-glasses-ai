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
/// English + Spanish mode runs TWO recognizers (en-US and es-MX) fed from the same audio tap. The wake
/// phrase can fire from either; for each question one transcript is chosen with `TranscriptPicker`
/// (language agreement via NLLanguageRecognizer, then confidence, then length). If the second recognizer
/// cannot start (iOS limits concurrent recognizers), the listener keeps the working one and reports it.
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
    var disabled = false
    init(localeID: String, recognizer: SFSpeechRecognizer, onDevice: Bool) {
      self.localeID = localeID; self.recognizer = recognizer; self.onDevice = onDevice
    }
    var languageCode: String { ListeningLanguage.languageCode(of: localeID) }
  }

  private let engine = AVAudioEngine()
  private let box = RequestBox()
  private var slots: [Slot] = []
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

    // One recognizer per language. In English + Spanish mode the first that works is the primary;
    // if the other one isn't available we carry on with the primary alone and say so.
    let ids = ListeningLanguage.localeIDs(for: config.localeID)
    var built: [Slot] = []
    var unavailable: [String] = []
    for id in ids {
      if let rec = SFSpeechRecognizer(locale: Locale(identifier: id)), rec.isAvailable {
        built.append(Slot(localeID: id, recognizer: rec, onDevice: rec.supportsOnDeviceRecognition && config.requireOnDevice))
      } else {
        unavailable.append(id)
      }
    }
    guard !built.isEmpty else {
      throw ListenerError.recognizerUnavailable(ids.map { ListeningLanguage.languageName($0) }.joined(separator: " / "))
    }

    let snap = try AudioRoute.configure(allowPhoneFallback: config.allowPhoneFallback)
    routeSummary = snap.summary

    self.config = config
    self.matcher = m
    self.slots = built
    recentErrors = []
    updateSummary()
    if let missing = unavailable.first, let kept = built.first {
      onNotice?(ListeningLanguage.fallbackNotice(dropped: missing, kept: kept.localeID))
    } else {
      onNotice?(nil)
    }

    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else { throw ListenerError.noAudioInput }
    input.removeTap(onBus: 0)
    let box = self.box
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in box.append(buffer) }
    engine.prepare()
    try engine.start()

    resetCapture()
    beginRecognitionTask()
    phase = .listening
    startMonitor()
    observeAudioNotifications()
  }

  private var activeSlots: [Slot] { slots.filter { !$0.disabled } }

  private func updateSummary() {
    let act = activeSlots
    usingOnDevice = !act.isEmpty && act.allSatisfy { $0.onDevice }
    recognizerSummary = act
      .map { "\(ListeningLanguage.languageName($0.localeID)) \($0.onDevice ? "on-device" : "server")" }
      .joined(separator: ", ")
  }

  func stop() {
    monitor?.cancel(); monitor = nil
    generation += 1
    cancelTasks()
    box.set([])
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
        Task { @MainActor [weak self] in
          self?.handleRecognition(slot: index, text: text, confidence: confidence, isFinal: isFinal, failed: failed, generation: gen)
        }
      }
    }
    box.set(requests)
    taskStartedAt = Date()
  }

  private func contextualStrings(for slot: Slot, config cfg: Config) -> [String] {
    var context = [cfg.wakePhrase, "hey jay bee", "hey JV", "hey J B", "JB", "jay bee"] + cfg.startPhrases
    if cfg.mode == .utterance {
      context += ["controller", "station", "undo", "delete last", "stop punch list", "add issue"]
    }
    if slot.languageCode == "es" {
      context += ["oye JB", "ey JB", "hey JB", "jota be", "agregar problema", "añadir problema", "nuevo problema",
                  "listo", "terminado", "cancelar", "deshacer", "controlador", "estación", "dile a JB"]
    }
    return context.filter { !$0.isEmpty }
  }

  private func restartTaskIfNeeded() {
    guard phase == .listening else { return }
    resetCapture()
    beginRecognitionTask()
  }

  private func handleRecognition(slot index: Int, text: String?, confidence: Double, isFinal: Bool, failed: Bool, generation gen: Int) {
    guard gen == generation, phase != .stopped, phase != .handoff, slots.indices.contains(index) else { return }
    let slot = slots[index]
    guard !slot.disabled else { return }

    if let text, !text.isEmpty {
      slot.text = text
      slot.confidence = confidence
      slot.quickFailures = 0
      refreshTranscript()
    }

    guard isFinal || failed else { return }
    slot.ended = true

    // A recognizer that dies right away without hearing anything is probably not allowed to run
    // (iOS limits concurrent recognizers) — after two quick failures drop it for this session.
    if failed, slot.text.isEmpty, Date().timeIntervalSince(slot.startedAt) < 1.5 {
      slot.quickFailures += 1
      if slot.quickFailures >= 2, activeSlots.count > 1 {
        dropSlot(slot)
        if phase == .listening { scheduleRestart() }
        return
      }
    }

    let stillRunning = activeSlots.contains { !$0.ended }
    if phase == .awake {
      // Wait for the other recognizer too; once every recognizer has ended, use what we have.
      if !stillRunning {
        if !currentQuestion.isEmpty { finishQuestion() } else { cancelAwake() }
      }
      return
    }
    if failed {
      let now = Date()
      recentErrors = recentErrors.filter { now.timeIntervalSince($0) < 10 } + [now]
      if recentErrors.count > 6 * max(1, activeSlots.count) {
        onProblem?("Speech recognition keeps failing. Check the Speech Recognition permission and try again.")
        return
      }
    }
    // Normal ~1 minute rollover or "no speech detected": start fresh tasks (for all recognizers together).
    scheduleRestart()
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

  private func dropSlot(_ slot: Slot) {
    slot.disabled = true
    slot.task?.cancel(); slot.task = nil
    updateSummary()
    if let kept = activeSlots.first {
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
    func wakeRemainder() -> (matched: Bool, text: String) {
      let matchedCands: [TranscriptCandidate] = candidates.compactMap { c in
        guard let m = matcher.lastMatch(in: c.text) else { return nil }
        return TranscriptCandidate(localeID: c.localeID, text: m.remainder, confidence: c.confidence)
      }
      guard !matchedCands.isEmpty else { return (false, "") }
      return (true, pickTranscript(matchedCands)?.text ?? "")
    }
    func wholeText() -> String {
      (pickTranscript(candidates)?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    if cfg.mode == .utterance && !cfg.requireWakePhrase {
      let text = wholeText()
      guard !text.isEmpty else { return }
      applyCapture(text: text, announceWake: true)
      return
    }

    if cfg.requireWakePhrase {
      let w = wakeRemainder()
      if w.matched { applyCapture(text: w.text, announceWake: true) }
      return
    }

    // Wake phrase not required, normal Q&A: a wake phrase (if said) is stripped, otherwise the whole utterance is the question.
    if cfg.mode == .wakeWord {
      let w = wakeRemainder()
      if w.matched { applyCapture(text: w.text, announceWake: true); return }
      let text = wholeText()
      guard !text.isEmpty else { return }
      applyCapture(text: text, announceWake: true)
    }
  }

  private func applyCapture(text: String, announceWake: Bool) {
    switch phase {
    case .listening:
      phase = .awake
      awakeSince = Date()
      lastChange = Date()
      currentQuestion = text
      if announceWake { onWake?() }
    case .awake:
      if text != currentQuestion {
        currentQuestion = text
        lastChange = Date()
      }
    default:
      break
    }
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
      // Roll the recogniser over every ~50 s, but only while nobody is mid-sentence.
      if now.timeIntervalSince(taskStartedAt) > 50, now.timeIntervalSince(lastChange) > 1.5 {
        restartTaskIfNeeded()
      }
    case .awake:
      let quiet = now.timeIntervalSince(lastChange)
      let age = now.timeIntervalSince(awakeSince)
      let nearTaskLimit = now.timeIntervalSince(taskStartedAt) > 55
      if !currentQuestion.isEmpty && (quiet >= cfg.silenceTimeout || age >= 25 || (nearTaskLimit && quiet >= 0.4)) {
        finishQuestion()
      } else if currentQuestion.isEmpty && age >= 7 {
        cancelAwake()   // only said the wake phrase, then nothing
      }
    default:
      break
    }
  }

  private func finishQuestion() {
    guard phase == .awake else { return }
    let q = currentQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
    phase = .handoff
    onQuestion?(q)
  }

  private func cancelAwake() {
    guard phase == .awake else { return }
    phase = .listening
    onWakeCancelled?()
    restartTaskIfNeeded()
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
    observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
      guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
            let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
      Task { @MainActor in self?.handleRouteChange(reason) }
    })
  }

  private func handleInterruption(_ type: AVAudioSession.InterruptionType) {
    switch type {
    case .began:
      cancelTasks()
      if engine.isRunning { engine.pause() }
    case .ended:
      // The assistant coordinator resumes listening after it has saved any in-progress
      // punch-list item and spoken the "Back on" cue. Do not auto-restart here.
      break
    @unknown default: break
    }
  }

  private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason) {
    guard phase == .listening || phase == .awake, let cfg = config else { return }
    switch reason {
    case .newDeviceAvailable, .oldDeviceUnavailable:
      // Glasses connected/dropped: re-pick the HFP mic and restart the engine tap.
      engine.stop()
      engine.inputNode.removeTap(onBus: 0)
      do {
        let snap = try AudioRoute.configure(allowPhoneFallback: cfg.allowPhoneFallback)
        routeSummary = snap.summary
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { throw ListenerError.noAudioInput }
        let box = self.box
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in box.append(buffer) }
        engine.prepare()
        try engine.start()
        restartTaskIfNeeded()
      } catch {
        onProblem?(error.localizedDescription)
      }
    default:
      routeSummary = AudioRoute.snapshot().summary
    }
  }
}
