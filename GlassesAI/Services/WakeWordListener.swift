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

  var onWake: (() -> Void)?
  var onWakeCancelled: (() -> Void)?
  var onQuestion: ((String) -> Void)?
  var onProblem: ((String) -> Void)?

  // Audio-thread-safe handoff of buffers to whichever request is current.
  private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); request = r; lock.unlock() }
    func append(_ b: AVAudioPCMBuffer) { lock.lock(); let r = request; lock.unlock(); r?.append(b) }
  }

  private let engine = AVAudioEngine()
  private let box = RequestBox()
  private var recognizer: SFSpeechRecognizer?
  private var task: SFSpeechRecognitionTask?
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
    guard let rec = SFSpeechRecognizer(locale: Locale(identifier: config.localeID)), rec.isAvailable else {
      throw ListenerError.recognizerUnavailable(config.localeID)
    }

    let snap = try AudioRoute.configure(allowPhoneFallback: config.allowPhoneFallback)
    routeSummary = snap.summary

    self.config = config
    self.matcher = m
    self.recognizer = rec
    usingOnDevice = rec.supportsOnDeviceRecognition && config.requireOnDevice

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

  func stop() {
    monitor?.cancel(); monitor = nil
    generation += 1
    task?.cancel(); task = nil
    box.set(nil)
    if engine.isRunning { engine.stop() }
    engine.inputNode.removeTap(onBus: 0)
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()
    phase = .stopped
    liveTranscript = ""
    currentQuestion = ""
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
    guard let rec = recognizer, let cfg = config else { return }
    task?.cancel()
    generation += 1
    let gen = generation

    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    req.taskHint = .dictation
    req.addsPunctuation = false
    var context = [cfg.wakePhrase, "hey jay bee", "hey JV", "hey J B", "JB", "jay bee"] + cfg.startPhrases
    if cfg.mode == .utterance {
      context += ["controller", "station", "undo", "delete last", "stop punch list", "add issue"]
    }
    req.contextualStrings = context.filter { !$0.isEmpty }
    if cfg.requireOnDevice && rec.supportsOnDeviceRecognition {
      req.requiresOnDeviceRecognition = true
    }
    box.set(req)
    taskStartedAt = Date()

    task = rec.recognitionTask(with: req) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString
      let isFinal = result?.isFinal ?? false
      let failed = error != nil
      Task { @MainActor [weak self] in
        self?.handleRecognition(text: text, isFinal: isFinal, failed: failed, generation: gen)
      }
    }
  }

  private func restartTaskIfNeeded() {
    guard phase == .listening else { return }
    resetCapture()
    beginRecognitionTask()
  }

  private func handleRecognition(text: String?, isFinal: Bool, failed: Bool, generation gen: Int) {
    guard gen == generation, phase != .stopped, phase != .handoff else { return }

    if let text, !text.isEmpty {
      if text != liveTranscript { lastChange = Date() }
      liveTranscript = text
      process(transcript: text)
    }

    if isFinal || failed {
      if phase == .awake {
        // Recogniser ended on its own: use what we have, if anything.
        if !currentQuestion.isEmpty { finishQuestion() } else { cancelAwake() }
        return
      }
      if failed {
        let now = Date()
        recentErrors = recentErrors.filter { now.timeIntervalSince($0) < 10 } + [now]
        if recentErrors.count > 6 {
          onProblem?("Speech recognition keeps failing. Check the Speech Recognition permission and try again.")
          return
        }
      }
      // Normal ~1 minute rollover or "no speech detected": start a fresh task.
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 300_000_000)
        self.restartTaskIfNeeded()
      }
    }
  }

  private func process(transcript: String) {
    guard let cfg = config else { return }

    if cfg.mode == .utterance && !cfg.requireWakePhrase {
      let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { return }
      applyCapture(text: text, announceWake: true)
      return
    }

    if cfg.requireWakePhrase, let m = matcher.lastMatch(in: transcript) {
      applyCapture(text: m.remainder, announceWake: true)
      return
    }
    if !cfg.requireWakePhrase, cfg.mode == .wakeWord, let m = matcher.lastMatch(in: transcript) {
      applyCapture(text: m.remainder, announceWake: true)
      return
    }
    // When the wake phrase is not required, treat a finished Q&A utterance as a question.
    if !cfg.requireWakePhrase, cfg.mode == .wakeWord {
      let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { return }
      applyCapture(text: text, announceWake: true)
      return
    }
    if cfg.requireWakePhrase { return }
    for phrase in cfg.startPhrases {
      let sm = WakeWordMatcher(phrase: phrase)
      guard sm.isValid, let m = sm.lastMatch(in: transcript) else { continue }
      // Pass the command itself so the coordinator can classify "start punch list …".
      let command = m.remainder.isEmpty ? phrase : "\(phrase) \(m.remainder)"
      applyCapture(text: command, announceWake: true)
      return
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
      task?.cancel()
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
