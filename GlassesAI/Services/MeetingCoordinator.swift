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

  private let engineAudio = AVAudioEngine()
  private let client = ChatClient()
  private let requestBox = MeetingRequestBox()
  private var recognition: SFSpeechRecognitionTask?
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var locale = "en-US"
  private var tapInstalled = false
  private var observers: [NSObjectProtocol] = []
  private var loop: Task<Void, Never>?
  private var ownMic = false
  private var generation = 0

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
    guard engine.session?.isOpen != true else { return }
    engine.idleLimit = MeetingPreferences.load().idleLimit
    let device = currentDevice()
    let source = MeetingSourceMap.source(for: device.kind)
    _ = engine.start(title: title, source: source, device: device.badge, at: Date())
    statusLabel = "Recording meeting"
    capturePaused = false
    persist()
    observe()
    AssistLiveActivity.start(status: "Recording meeting")
    AssistLiveActivity.update(status: "Recording meeting", lastAnswer: device.badge, source: device.badge)
    if MeetingRuntime.assistIsRunning() {
      statusLabel = "Recording meeting — using Conversation Assist mic"
    } else {
      loop = Task { await self.runMic() }
    }
    loopIdle()
  }

  func end() {
    guard engine.session?.isOpen == true else { return }
    _ = engine.end(at: Date())
    stopMic()
    showIdlePrompt = false
    statusLabel = "Meeting ended"
    capturePaused = false
    AssistLiveActivity.end()
    if let session = engine.session {
      past.insert(session, at: 0)
      persist()
      Task { await self.summarize(session) }
    }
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
    do {
      try await ConversationAssistPermissions.request()
      let preferred = MeetingPreferences.load().preferredDevice
      let snap = try AudioRoute.configure(allowPhoneFallback: AppSettings.load().allowPhoneMic, preferred: preferred)
      applyDevice(snap)
      try installTap()
      beginRecognition()
      ownMic = true
      statusLabel = "Recording meeting"
      BackgroundAudioKeeper.shared.start()
      var last = ""
      var changed = Date()
      var started = Date()
      while !Task.isCancelled, ownMic, engine.session?.isOpen == true, !capturePaused {
        try? await Task.sleep(nanoseconds: 300_000_000)
        let text = liveLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if text != last { last = text; changed = Date() }
        let idle = Date().timeIntervalSince(changed)
        if !text.isEmpty, idle >= Endpointing.silence(for: text) {
          noteUtterance(text: text, pitchHz: nil)
          liveLine = ""
          last = ""
          beginRecognition()
          started = Date()
        } else if RecognizerHealth.shouldRestart(taskAge: Date().timeIntervalSince(started), idle: idle) {
          beginRecognition()
          started = Date()
        }
      }
    } catch {
      statusLabel = error.localizedDescription
    }
  }

  private func stopMic() {
    generation += 1
    recognition?.cancel()
    recognition = nil
    request = nil
    requestBox.set(nil)
    if tapInstalled {
      engineAudio.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    if engineAudio.isRunning { engineAudio.stop() }
    ownMic = false
    liveLine = ""
  }

  private func installTap() throws {
    let input = engineAudio.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioRoute.RouteError.glassesMicUnavailable }
    if tapInstalled { input.removeTap(onBus: 0) }
    let box = requestBox
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      box.append(buffer)
    }
    tapInstalled = true
    engineAudio.prepare()
    try engineAudio.start()
  }

  private func beginRecognition() {
    generation += 1
    let gen = generation
    recognition?.cancel()
    guard let rec = SFSpeechRecognizer(locale: Locale(identifier: locale)), rec.isAvailable else {
      statusLabel = "Speech recognizer unavailable"
      return
    }
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    req.taskHint = .dictation
    req.addsPunctuation = true
    if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
    request = req
    requestBox.set(req)
    recognition = rec.recognitionTask(with: req) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString ?? ""
      let ended = error != nil || (result?.isFinal ?? false)
      Task { @MainActor in
        guard let self, gen == self.generation else { return }
        if !text.isEmpty { self.liveLine = text }
        _ = ended
      }
    }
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
    let snap = AudioRoute.snapshot()
    applyDevice(snap)
    guard engine.session?.isOpen == true, !capturePaused else { return }
    let label = AudioDeviceClassifier.classify(portName: snap.inputPortName, portType: snap.inputType)
    let source = MeetingSourceMap.source(for: label.kind)
    let step = engine.signal(.sourceChanged(source, device: label.badge), at: Date(), timeZone: .current)
    apply(step)
    persist()
    _ = try? AudioRoute.reassert(allowPhoneFallback: AppSettings.load().allowPhoneMic, preferred: MeetingPreferences.load().preferredDevice, reason: "meeting route")
  }

  /// iOS does not name the other app. A session interruption is treated as Zoom or a phone call holding the mic.
  private func zoomBegan() {
    guard engine.session?.isOpen == true else { return }
    stopMic()
    let step = engine.signal(.zoomBegan, at: Date(), timeZone: .current)
    capturePaused = true
    statusLabel = "Zoom or call — capture paused"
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
    AssistLiveActivity.update(status: "Recording meeting", lastAnswer: "", source: device.badge)
  }

  private func applyDevice(_ snap: AudioRoute.Snapshot) {
    let label = AudioDeviceClassifier.classify(portName: snap.inputPortName, portType: snap.inputType)
    deviceBadge = snap.inputPortName.isEmpty ? "No input" : label.badge
    routeBanner = AudioDeviceClassifier.banner(
      active: snap.inputPortName.isEmpty ? nil : label,
      preferred: MeetingPreferences.load().preferredDevice,
      allowPhoneFallback: AppSettings.load().allowPhoneMic)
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
    statusLabel = "Meeting ended"
    AssistLiveActivity.end()
    if let session = engine.session {
      past.insert(session, at: 0)
      persist()
      Task { await self.summarize(session) }
    }
  }

  private func summarize(_ session: MeetingSession) async {
    let transcript = session.transcriptText()
    guard !transcript.isEmpty else { return }
    var cfg = AppSettings.load().config(for: .xai)
    cfg.model = ConversationAssistModel.model(configured: cfg.model)
    cfg.reasoningEffort = "low"
    guard cfg.apiKey?.isEmpty == false else { return }
    do {
      let raw = try await client.ask(
        config: cfg, systemPrompt: MeetingNotes.promptPreamble, history: [], question: transcript,
        imageJPEG: nil, imageDetail: "low", timeout: 40, allowCapacityRetry: false)
      let notes = MeetingNotes.parse(raw)
      if var current = engine.session, current.id == session.id {
        current.summary = notes.summary
        current.actionItems = notes.actionItems
        current.decisions = notes.decisions
        engine.session = current
      }
      if let index = past.firstIndex(where: { $0.id == session.id }) {
        past[index].summary = notes.summary
        past[index].actionItems = notes.actionItems
        past[index].decisions = notes.decisions
      }
      persist()
    } catch {
      statusLabel = "Transcript saved. Summary failed: \(error.localizedDescription)"
    }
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
