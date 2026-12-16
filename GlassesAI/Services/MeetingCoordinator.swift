import AVFoundation
import Speech
import SwiftUI

/// Live meeting transcript. One session stays open when the audio route changes or a Zoom call ends.
/// Audio is never written. iOS will not let this app record Zoom's playback or share the mic while Zoom holds it,
/// so a Zoom segment is marked paused and filled later from an imported transcript.
@MainActor
final class MeetingCoordinator: ObservableObject {
  @Published var engine = MeetingEngine()
  @Published var past: [MeetingSession] = []
  @Published var statusLabel = "No meeting"
  @Published var deviceBadge = "No input"
  @Published var routeBanner: String?
  @Published var liveLine = ""
  @Published var shareURL: URL?
  @Published var showIdlePrompt = false
  @Published var capturePaused = false
  @Published var inputLevel: Double = 0
  @Published var noAudioWarning = false
  @Published var listeningTitle = "No meeting"

  private let client = ChatClient()
  private let requestBox = MeetingRequestBox()
  private var recognition: SFSpeechRecognitionTask?
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var locale = "en-US"
  private var observers: [NSObjectProtocol] = []
  private var loop: Task<Void, Never>?
  private var ownMic = false
  private var generation = 0
  private var starting = false
  private var suppressRoute = false
  private var phoneFallback = false
  private var allowOnDevice = true
  private var recognitionFailures = 0
  private var routeGate = RouteChangeGate()
  private var routeFlush: Task<Void, Never>?
  private var lastAudible = Date()
  private var micRun = 0
  private var lastRecover = Date.distantPast
  private let levelMeter = MeetingLevelMeter()

  init() {
    let prefs = MeetingPreferences.load()
    engine.idleLimit = prefs.idleLimit
    if prefs.saveOnDevice, let data = UserDefaults.standard.data(forKey: MeetingPreferences.Keys.archive),
       let sessions = try? MeetingArchive.sessions(from: data) {
      past = sessions.filter { !$0.isOpen }
      if let open = sessions.last(where: \.isOpen) {
        engine.session = open
        engine.restoreActivity(open.segments.last?.lines.last?.at ?? open.startedAt)
        statusLabel = "Meeting in progress"
      }
    }
    refreshDevice()
  }

  var recentContext: String { engine.session?.transcriptText(limit: 2500) ?? "" }

  func start(title: String) {
    guard engine.session?.isOpen != true, !starting else { return }
    engine.idleLimit = MeetingPreferences.load().idleLimit
    starting = true
    suppressRoute = true
    noAudioWarning = false
    inputLevel = 0
    phoneFallback = false
    allowOnDevice = true
    recognitionFailures = 0
    let device = currentDevice()
    let source = MeetingSourceMap.source(for: device.kind)
    _ = engine.start(title: title, source: source, device: device.badge, at: Date())
    statusLabel = "Starting…"
    listeningTitle = "Starting…"
    deviceBadge = device.badge
    capturePaused = false
    persist()
    observe()
    AssistLiveActivity.start(status: "Starting…")
    if MeetingRuntime.assistIsRunning() {
      starting = false
      suppressRoute = false
      listeningTitle = "Listening via \(device.badge)"
      statusLabel = "Listening via \(device.badge)"
      AssistLiveActivity.update(status: statusLabel, lastAnswer: "", source: device.badge)
    } else {
      loop = Task { await self.runMic() }
    }
    loopIdle()
  }

  func end() {
    guard engine.session?.isOpen == true else { return }
    _ = engine.end(at: Date())
    stopMic()
    releaseMeetingAudio()
    showIdlePrompt = false
    noAudioWarning = false
    starting = false
    statusLabel = "Meeting ended"
    listeningTitle = deviceBadge
    capturePaused = false
    AssistLiveActivity.end()
    if let session = engine.session {
      past.insert(session, at: 0)
      persist()
      Task { await self.summarize(session) }
    }
  }

  func usePhoneMicrophone() {
    guard engine.session?.isOpen == true, !capturePaused else { return }
    phoneFallback = true
    noAudioWarning = false
    statusLabel = "Starting…"
    listeningTitle = "Starting…"
    loop?.cancel()
    stopMic()
    loop = Task { await self.runMic() }
  }

  func pick(source: MeetingSource) {
    guard engine.session?.isOpen == true else { return }
    let device = source == .zoom ? "Zoom" : currentDevice().badge
    let step = engine.signal(.sourceChanged(source, device: device), at: Date(), timeZone: .current)
    apply(step)
    capturePaused = engine.session?.segments.last?.capturePaused == true
    if capturePaused { stopMic() } else { resumeOwnMicIfNeeded() }
    persist()
  }

  func importTranscript(_ raw: String) {
    let cues = ZoomTranscript.parse(raw)
    guard !cues.isEmpty else { return }
    engine.importZoom(cues, at: Date(), timeZone: .current)
    persist()
  }

  func toggleBookmarkLast() {
    guard let id = engine.session?.segments.last?.lines.last?.id else { return }
    engine.toggleBookmark(id)
    persist()
  }

  func confirmIdleEnd() {
    _ = engine.confirmIdleEnd(at: Date())
    showIdlePrompt = false
    if engine.session?.endedAt != nil { endAlreadyClosed() }
  }

  func keepGoing() {
    engine.idlePromptDue = false
    showIdlePrompt = false
    engine.restoreActivity(Date())
  }

  func noteUtterance(text: String, pitchHz: Double?) {
    guard engine.session?.isOpen == true, engine.session?.segments.last?.capturePaused != true else { return }
    let speaker = MeetingSpeaker.label(pitchHz: pitchHz, profile: ConversationAssistSettings.load().voiceProfile)
    engine.addLine(speaker: speaker, text: text, at: Date())
    persist()
  }

  func yieldMic() {
    stopMic()
    if engine.session?.isOpen == true, !capturePaused {
      statusLabel = "Recording meeting — using Conversation Assist mic"
    }
  }

  func resumeOwnMicIfNeeded() {
    guard engine.session?.isOpen == true, !capturePaused, !MeetingRuntime.assistIsRunning(), !ownMic else { return }
    loop = Task { await self.runMic() }
  }

  // MARK: - Mic

  private func runMic() async {
    micRun += 1
    let run = micRun
    suppressRoute = true
    starting = true
    statusLabel = "Starting…"
    listeningTitle = "Starting…"
    do {
      // Speech and microphone permission dialogs stay on the main actor.
      try await ConversationAssistPermissions.request()
      guard engine.session?.isOpen == true else { return }
      requestBox.set(nil)
      let box = requestBox
      let meter = levelMeter
      let preferred: PreferredAudioDevice = phoneFallback ? .builtInMic : MeetingPreferences.load().preferredDevice
      try await AudioCapture.shared.start(
        owner: .meeting,
        allowPhone: phoneFallback || AppSettings.load().allowPhoneMic,
        preferred: preferred,
        exclusive: true,
        onPCM: { floats, _ in meter.set(Self.rms(floats)) },
        onSpeech: { buffer in box.append(buffer) },
        log: { _ in }
      )
      guard engine.session?.isOpen == true else {
        AudioCapture.shared.stop(owner: .meeting)
        return
      }
      beginRecognition()
      let snap = AudioRoute.snapshot()
      let label = label(for: snap)
      engine.adoptInitialInput(portUID: snap.inputUID, source: MeetingSourceMap.source(for: label.kind), device: label.badge)
      routeGate.reset(uid: snap.inputUID)
      applyDevice(snap)
      ownMic = true
      starting = false
      suppressRoute = false
      lastAudible = Date()
      noAudioWarning = false
      let title = "Listening via \(deviceBadge)"
      statusLabel = title
      listeningTitle = title
      BackgroundAudioKeeper.shared.start()
      AssistLiveActivity.update(status: title, lastAnswer: "", source: deviceBadge)
      await listenLoop(run: run)
    } catch {
      starting = false
      suppressRoute = false
      ownMic = false
      let ns = error as NSError
      let message = AudioStartup.friendlyMessage(domain: ns.domain, code: ns.code)
      statusLabel = message
      listeningTitle = message
    }
  }

  private func listenLoop(run: Int) async {
    var last = ""
    var changed = Date()
    var started = Date()
    while !Task.isCancelled, run == micRun, ownMic, engine.session?.isOpen == true, !capturePaused {
      try? await Task.sleep(nanoseconds: 300_000_000)
      guard !Task.isCancelled, run == micRun else { return }
      let level = levelMeter.get()
      inputLevel = min(1, Double(level) * 8)
      if level >= MeetingAudioPolicy.audibleFloor {
        lastAudible = Date()
        noAudioWarning = false
      } else if Date().timeIntervalSince(lastAudible) >= MeetingAudioPolicy.silenceLimit {
        noAudioWarning = true
      }
      let text = liveLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if text != last { last = text; changed = Date() }
      let idle = Date().timeIntervalSince(changed)
      if !text.isEmpty, idle >= Endpointing.silence(for: text) {
        noteUtterance(text: text, pitchHz: nil)
        liveLine = ""
        last = ""
        beginRecognition()
        started = Date()
      } else if recognitionFailures < 3, RecognizerHealth.shouldRestart(taskAge: Date().timeIntervalSince(started), idle: idle) {
        beginRecognition()
        started = Date()
      }
      if ownMic, !AudioCapture.shared.isRunning, !suppressRoute, Date().timeIntervalSince(lastRecover) > 2 {
        lastRecover = Date()
        await recoverCapture()
        started = Date()
      }
    }
  }

  private func recoverCapture() async {
    suppressRoute = true
    defer { suppressRoute = false }
    do {
      requestBox.set(nil)
      try await installTap()
      beginRecognition()
      let snap = AudioRoute.snapshot()
      routeGate.reset(uid: snap.inputUID)
      engine.adoptInitialInput(portUID: snap.inputUID, source: MeetingSourceMap.source(for: label(for: snap).kind), device: label(for: snap).badge)
      applyDevice(snap)
      lastAudible = Date()
    } catch {
      let ns = error as NSError
      statusLabel = AudioStartup.friendlyMessage(domain: ns.domain, code: ns.code)
    }
  }

  private func stopMic() {
    generation += 1
    requestBox.set(nil)
    recognition?.cancel()
    recognition = nil
    request = nil
    AudioCapture.shared.stop(owner: .meeting)
    ownMic = false
    liveLine = ""
    inputLevel = 0
  }

  /// Other apps may offer to resume. Not called while Conversation Assist still needs the microphone.
  private func releaseMeetingAudio() {
    guard !MeetingRuntime.assistIsRunning() else { return }
    BackgroundAudioKeeper.shared.stop()
    AudioRoute.deactivate()
  }

  private func installTap() async throws {
    let box = requestBox
    let meter = levelMeter
    let preferred: PreferredAudioDevice = phoneFallback ? .builtInMic : MeetingPreferences.load().preferredDevice
    try await AudioCapture.shared.start(
      owner: .meeting,
      allowPhone: phoneFallback || AppSettings.load().allowPhoneMic,
      preferred: preferred,
      exclusive: true,
      onPCM: { floats, _ in meter.set(Self.rms(floats)) },
      onSpeech: { buffer in box.append(buffer) },
      log: { _ in }
    )
  }

  private func beginRecognition() {
    generation += 1
    let gen = generation
    recognition?.cancel()
    guard let rec = SFSpeechRecognizer(locale: Locale(identifier: locale)), rec.isAvailable else {
      statusLabel = "Speech recognition isn't available. Turn it on for Glasses AI in Settings."
      return
    }
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    req.taskHint = .dictation
    req.addsPunctuation = true
    if allowOnDevice, rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
    request = req
    requestBox.set(req)
    recognition = rec.recognitionTask(with: req) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString ?? ""
      let failed = error != nil
      Task { @MainActor in
        guard let self, gen == self.generation else { return }
        if !text.isEmpty {
          self.liveLine = text
          self.recognitionFailures = 0
        }
        guard failed, text.isEmpty else { return }
        self.recognitionFailures += 1
        if self.recognitionFailures == 1, self.allowOnDevice {
          self.allowOnDevice = false
          self.beginRecognition()
        } else if self.recognitionFailures >= 3 {
          self.statusLabel = "Listening via \(self.deviceBadge). Speech recognition isn't receiving words."
        }
      }
    }
  }

  nonisolated private static func rms(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    var sum: Float = 0
    for value in samples { sum += value * value }
    return (sum / Float(samples.count)).squareRoot()
  }

  private func loopIdle() {
    Task { @MainActor [weak self] in
      while self?.engine.session?.isOpen == true {
        try? await Task.sleep(nanoseconds: 15_000_000_000)
        guard let self else { return }
        self.engine.idleLimit = MeetingPreferences.load().idleLimit
        let step = self.engine.checkIdle(now: Date())
        if case .promptToEnd = step { self.showIdlePrompt = true }
      }
    }
  }

  // MARK: - Route

  private func observe() {
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()
    let route = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.routeChanged() }
    }
    let interrupt = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
      let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
      let kind = AVAudioSession.InterruptionType(rawValue: raw)
      let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
      Task { @MainActor in
        if kind == .began { self?.zoomBegan() }
        else if kind == .ended { self?.zoomEnded(resume: options.contains(.shouldResume)) }
      }
    }
    observers.append(contentsOf: [route, interrupt])
  }

  private func routeChanged() {
    if suppressRoute || starting { return }
    let snap = AudioRoute.snapshot()
    guard engine.session?.isOpen == true, !capturePaused else {
      applyDevice(snap)
      return
    }
    if routeGate.note(uid: snap.inputUID, at: Date()) {
      acceptRoute(snap)
    } else if !routeGate.stagedUID.isEmpty {
      scheduleRouteFlush()
    } else if ownMic, !AudioCapture.shared.isRunning, Date().timeIntervalSince(lastRecover) > 2 {
      lastRecover = Date()
      Task { await self.recoverCapture() }
    }
  }

  private func scheduleRouteFlush() {
    routeFlush?.cancel()
    routeFlush = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 700_000_000)
      guard let self, !Task.isCancelled, !self.suppressRoute else { return }
      let snap = AudioRoute.snapshot()
      guard self.routeGate.flush(at: Date()) else { return }
      self.acceptRoute(snap)
    }
  }

  private func acceptRoute(_ snap: AudioRoute.Snapshot) {
    let device = label(for: snap)
    let step = engine.noteInputPort(
      portUID: snap.inputUID,
      source: MeetingSourceMap.source(for: device.kind),
      device: device.badge,
      at: Date(),
      timeZone: .current)
    apply(step)
    applyDevice(snap)
    let title = "Listening via \(deviceBadge)"
    statusLabel = title
    listeningTitle = title
    persist()
    AssistLiveActivity.update(status: title, lastAnswer: "", source: deviceBadge)
    guard ownMic else { return }
    Task { await self.recoverCapture() }
  }

  /// iOS does not name the other app. A session interruption is treated as Zoom or a phone call holding the mic.
  private func zoomBegan() {
    guard engine.session?.isOpen == true else { return }
    stopMic()
    let step = engine.signal(.zoomBegan, at: Date(), timeZone: .current)
    capturePaused = true
    listeningTitle = "Zoom or call — capture paused"
    statusLabel = listeningTitle
    apply(step)
    AssistLiveActivity.update(status: statusLabel, lastAnswer: "", source: "Zoom (paused capture)")
    persist()
  }

  private func zoomEnded(resume: Bool) {
    guard engine.session?.isOpen == true, capturePaused else { return }
    guard resume else { return }
    let device = currentDevice()
    let source = MeetingSourceMap.source(for: device.kind)
    let step = engine.signal(.zoomEnded(resume: source, device: device.badge), at: Date(), timeZone: .current)
    capturePaused = false
    apply(step)
    persist()
    resumeOwnMicIfNeeded()
    let title = "Listening via \(device.badge)"
    statusLabel = title
    listeningTitle = title
    AssistLiveActivity.update(status: title, lastAnswer: "", source: device.badge)
  }

  private func label(for snap: AudioRoute.Snapshot) -> AudioDeviceLabel {
    if snap.inputPortName.isEmpty { return AudioDeviceLabel(kind: .builtInMic, name: "iPhone microphone") }
    return AudioDeviceClassifier.classify(portName: snap.inputPortName, portType: snap.inputType)
  }

  private func applyDevice(_ snap: AudioRoute.Snapshot) {
    let label = label(for: snap)
    deviceBadge = snap.inputPortName.isEmpty ? "iPhone microphone" : label.badge
    if !starting { listeningTitle = "Listening via \(deviceBadge)" }
    routeBanner = AudioDeviceClassifier.banner(
      active: snap.inputPortName.isEmpty ? nil : label,
      preferred: phoneFallback ? .builtInMic : MeetingPreferences.load().preferredDevice,
      allowPhoneFallback: phoneFallback || AppSettings.load().allowPhoneMic)
  }

  private func currentDevice() -> AudioDeviceLabel {
    let snap = AudioRoute.snapshot()
    if snap.inputPortName.isEmpty { return AudioDeviceLabel(kind: .builtInMic, name: "iPhone microphone") }
    return AudioDeviceClassifier.classify(portName: snap.inputPortName, portType: snap.inputType)
  }

  private func refreshDevice() { applyDevice(AudioRoute.snapshot()) }

  private func apply(_ step: MeetingStep) {
    if case .promptToEnd = step { showIdlePrompt = true }
  }

  private func endAlreadyClosed() {
    stopMic()
    releaseMeetingAudio()
    statusLabel = "Meeting ended"
    AssistLiveActivity.end()
    if let session = engine.session {
      past.insert(session, at: 0)
      persist()
      Task { await self.summarize(session) }
    }
  }

  private func summarize(_ session: MeetingSession) async {
    if let placeholder = MeetingAudioPolicy.placeholderIfSilent(session) {
      store(notes: placeholder, id: session.id)
      return
    }
    let transcript = MeetingAudioPolicy.spokenText(session)
    var cfg = AppSettings.load().config(for: .xai)
    cfg.model = ConversationAssistModel.model(configured: cfg.model)
    cfg.reasoningEffort = "low"
    guard cfg.apiKey?.isEmpty == false else { return }
    do {
      let raw = try await client.ask(
        config: cfg, systemPrompt: MeetingNotes.promptPreamble, history: [], question: transcript,
        imageJPEG: nil, imageDetail: "low", timeout: 40, allowCapacityRetry: false)
      store(notes: MeetingNotes.parse(raw), id: session.id)
    } catch {
      statusLabel = "Transcript saved. Summary failed: \(error.localizedDescription)"
    }
  }

  private func store(notes: MeetingNotes, id: UUID) {
    if var current = engine.session, current.id == id {
      current.summary = notes.summary
      current.actionItems = notes.actionItems
      current.decisions = notes.decisions
      engine.session = current
    }
    if let index = past.firstIndex(where: { $0.id == id }) {
      past[index].summary = notes.summary
      past[index].actionItems = notes.actionItems
      past[index].decisions = notes.decisions
    }
    persist()
  }

  func exportCurrent() {
    guard let session = engine.session ?? past.first else { return }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(session.id.uuidString.prefix(8)).md")
    try? MeetingNotes.markdown(session).data(using: .utf8)?.write(to: url)
    shareURL = url
  }

  private func persist() {
    guard MeetingPreferences.load().saveOnDevice else { return }
    var all = past
    if let open = engine.session, open.isOpen { all.append(open) }
    if let data = try? MeetingArchive.data(all) {
      UserDefaults.standard.set(data, forKey: MeetingPreferences.Keys.archive)
    }
  }
}

@MainActor
enum MeetingRuntime {
  static weak var meeting: MeetingCoordinator?
  static var assistIsRunning: () -> Bool = { false }

  static func note(text: String, pitchHz: Double?) {
    meeting?.noteUtterance(text: text, pitchHz: pitchHz)
  }

  static func recentContext() -> String { meeting?.recentContext ?? "" }
}

private final class MeetingLevelMeter: @unchecked Sendable {
  private let lock = NSLock()
  private var rms: Float = 0
  func set(_ value: Float) { lock.lock(); rms = value; lock.unlock() }
  func get() -> Float { lock.lock(); defer { lock.unlock() }; return rms }
}

private final class MeetingRequestBox: @unchecked Sendable {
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

enum ConversationAssistPermissions {
  static func request() async throws {
    let speech = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
      SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
    }
    guard speech == .authorized else { throw AudioRoute.RouteError.glassesMicUnavailable }
    let mic = await AVAudioApplication.requestRecordPermission()
    guard mic else { throw AudioRoute.RouteError.glassesMicUnavailable }
  }
}
