import AudioToolbox
import AVFoundation
import SwiftUI
import UIKit

/// The brain: wake word -> (camera on) -> question -> frame grab -> AI -> spoken answer -> listen again.
/// Also owns Punch List mode: wake-phrase (or continuous) listening, one item per utterance,
/// optional Send-to-JB upload, and phone-call interruption handling.
@MainActor
final class AssistantCoordinator: ObservableObject {
  enum State: Equatable {
    case off
    case starting
    case listening
    case heardWake
    case thinking
    case speaking
    case paused(String)
    case failed(String)

    var label: String {
      switch self {
      case .off: return "Off"
      case .starting: return "Starting…"
      case .listening: return "Listening for wake word"
      case .heardWake: return "Listening to your question…"
      case .thinking: return "Thinking…"
      case .speaking: return "Speaking"
      case .paused(let m): return m
      case .failed(let m): return m
      }
    }
    var isRunning: Bool {
      switch self { case .off, .failed: return false; default: return true }
    }
    var isFailed: Bool { if case .failed = self { return true }; return false }
  }

  struct LogEntry: Identifiable {
    let id = UUID()
    let time = Date()
    let text: String
  }

  @Published private(set) var state: State = .off
  @Published private(set) var lastQuestion = ""
  @Published private(set) var lastAnswer = ""
  @Published private(set) var lastImage: UIImage?
  @Published private(set) var log: [LogEntry] = []
  /// Shown after the status, e.g. "English only — Spanish recognizer couldn't start". nil when all is well.
  @Published private(set) var listenerNotice: String?
  /// "xAI key rejected - paste a new key in Settings" while the saved key is being refused.
  @Published private(set) var keyNotice: String?

  @Published private(set) var punchListActive = false
  @Published private(set) var currentList: PunchList?
  @Published var lists: [PunchList] = []
  @Published var punchStartedAt: Date?
  @Published var shareURL: URL?

  let glasses: GlassesManager
  let listener = WakeWordListener()
  let store = PunchListRepository()
  let jb = JBClient.shared
  private let speaker = Speaker()
  private let client = ChatClient()
  private var history = ConversationHistory()
  private var settings = AppSettings.load()
  private var captureStarted = false
  private var resumeListening = true
  private var resumeWakeWordAfterPunch = false
  private var sessionTask: Task<Void, Never>?
  private var punchTimerTask: Task<Void, Never>?
  private var audioInterrupted = false
  private var audioObservers: [NSObjectProtocol] = []
  private var lastQuestionLanguage: String?
  private var rejectedKeyFingerprint: Int?

  init(glasses: GlassesManager) {
    self.glasses = glasses
    listener.onWake = { [weak self] in self?.wakeHeard() }
    listener.onWakeCancelled = { [weak self] in self?.wakeCancelled() }
    listener.onQuestion = { [weak self] q in self?.questionHeard(q) }
    listener.onProblem = { [weak self] msg in self?.fail(msg) }
    glasses.onDiagnostic = { [weak self] msg in self?.note("🔎 \(msg)") }
    listener.onDiagnostic = { [weak self] msg in self?.note("🔎 \(msg)") }
    listener.onNotice = { [weak self] msg in
      guard let self else { return }
      if msg != self.listenerNotice, let msg { self.note("ℹ️ \(msg)") }
      self.listenerNotice = msg
    }
    observeAudioSession()
    reloadLists()
    jb.startPollingIfNeeded()
    Task { await self.retryPendingUploads(speakResult: false) }
  }

  var statusLabel: String {
    var base = baseStatusLabel
    if let k = keyNotice, !state.isFailed { base += " — \(k)" }
    if let n = listenerNotice, state == .listening || state == .heardWake { return "\(base) — \(n)" }
    return base
  }

  private var baseStatusLabel: String {
    if punchListActive {
      switch state {
      case .listening: return "Punch list — listening"
      case .heardWake: return "Punch list — capturing"
      case .thinking: return "Punch list — saving item…"
      case .speaking: return "Punch list — speaking"
      case .paused(let m): return "Punch list — \(m)"
      case .starting: return "Starting punch list…"
      default: return state.label
      }
    }
    return state.label
  }

  var punchElapsed: TimeInterval {
    guard let start = punchStartedAt else { return 0 }
    return Date().timeIntervalSince(start)
  }

  var punchAutoStopMinutes: Int { settings.punchListAutoStopMinutes }

  // MARK: - Public controls

  func start() {
    guard !state.isRunning else { return }
    settings = AppSettings.load()
    resumeListening = true
    resumeWakeWordAfterPunch = false
    state = .starting
    UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake
    sessionTask = Task {
      await warmUpGlasses()
      await startListening(mode: .wakeWord)
    }
  }

  func stop() {
    if punchListActive {
      sessionTask = Task { await finishPunchList(spoken: punchStopSummary(), resumeWakeWord: false) }
      return
    }
    teardownListening(idleTimer: true)
    state = .off
  }

  func stopSpeaking() { speaker.stop() }

  func clearConversation() { history.clear(); note("Conversation memory cleared") }

  func reloadLists() {
    lists = (try? store.loadAll()) ?? []
    if let id = currentList?.id { currentList = lists.first { $0.id == id } ?? currentList }
  }

  /// Starts Punch List mode from the button (or a typed/voice command).
  func startPunchList(title: String? = nil) {
    guard !punchListActive else {
      sessionTask = Task { await speak("Already in a punch list. Just describe the next problem.") }
      return
    }
    settings = AppSettings.load()
    let wasListening = state == .listening || state == .heardWake
    resumeListening = true
    resumeWakeWordAfterPunch = wasListening || state.isRunning
    sessionTask = Task { await beginPunchList(title: title) }
  }

  func stopPunchList() {
    guard punchListActive else { return }
    sessionTask = Task { await finishPunchList(spoken: punchStopSummary(), resumeWakeWord: resumeWakeWordAfterPunch) }
  }

  func undoLastPunchItem() {
    guard punchListActive else { return }
    sessionTask = Task { await undoLastItemAndSpeak() }
  }

  /// Ends the current punch list and uploads it to the JB inbox (Done / “Hey JB, done”).
  func sendCurrentPunchList() {
    sessionTask = Task { await finishAndSendPunchList() }
  }

  func setPunchSite(_ name: String) {
    sessionTask = Task { await applySite(name, speak: punchListActive) }
  }

  func scenePhaseDidChange(_ phase: ScenePhase) {
    if phase == .active {
      jb.sceneBecameActive()
      Task { await self.retryPendingUploads(speakResult: self.state.isRunning); await self.speakNewJBReplies() }
    }
  }

  /// Test helper: ask a typed question (uses the glasses camera if connected).
  func askTyped(_ question: String) {
    let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return }
    if punchListActive {
      guard state == .listening || state == .off else { return }
      settings = AppSettings.load()
      sessionTask = Task {
        if state == .listening { listener.stop() }
        await handlePunchUtterance(q)
      }
      return
    }
    guard state == .off || state == .listening else { return }
    settings = AppSettings.load()
    resumeListening = (state == .listening)
    sessionTask = Task {
      if state == .listening { listener.stop() }
      await answer(question: q)
    }
  }

  func retryPending(in listID: UUID) {
    sessionTask = Task { await retryPendingItems(listID: listID) }
  }

  func deleteList(_ id: UUID) {
    try? store.delete(id)
    if currentList?.id == id, !punchListActive { currentList = nil }
    reloadLists()
  }

  func exportShare(list: PunchList) {
    do {
      let tmp = FileManager.default.temporaryDirectory
      shareURL = try store.exportZip(list, to: tmp)
      note("Export ready: \(shareURL?.lastPathComponent ?? "")")
    } catch {
      note("Export failed: \(error.localizedDescription)")
    }
  }

  // MARK: - Pipeline

  private func warmUpGlasses() async {
    if glasses.isRegistered {
      let ok = await glasses.ensureSession()
      note(ok ? "Glasses session ready" : "Glasses session not ready (\(glasses.lastError ?? "unknown")). Questions will go without a photo until it connects.")
    } else {
      note("Glasses not connected via Meta AI yet - answering without photos.")
    }
  }

  private func startListening(mode: WakeWordListener.ListenMode) async {
    guard !Task.isCancelled else { return }
    settings = AppSettings.load()
    // Punch list can run offline (items saved as pending). Wake-word Q&A needs a key.
    if mode == .wakeWord {
      let cfg = settings.activeConfig
      if cfg.apiKey?.isEmpty != false {
        fail("No \(settings.provider.shortName) API key saved. Open Settings and add one.")
        return
      }
    }
    do {
      try await listener.start(config: .init(
        wakePhrase: settings.wakePhrase,
        startPhrases: PunchCommandParser.listenPhrases,
        localeID: settings.localeID,
        silenceTimeout: settings.silenceTimeout,
        requireOnDevice: settings.requireOnDevice,
        allowPhoneFallback: settings.allowPhoneMic,
        mode: mode,
        requireWakePhrase: settings.requireWakePhrase))
      state = .listening
      if mode == .utterance {
        let hint = settings.requireWakePhrase ? " — say “\(settings.wakePhrase)”, then the note" : ""
        note("Punch list listening\(hint) — \(listener.routeSummary) • \(listener.recognizerSummary)")
      } else if settings.requireWakePhrase {
        note("Listening for “\(settings.wakePhrase)” — \(listener.routeSummary) • \(listener.recognizerSummary)")
      } else {
        note("Listening (no wake phrase) — \(listener.routeSummary)")
      }
    } catch {
      fail(error.localizedDescription)
    }
  }

  private func wakeHeard() {
    // The camera is NOT started here: a Bluetooth Classic stream starves the glasses' HFP mic, so the
    // question is captured first with the mic untouched. The photo (if wanted) is taken after the question ends.
    note("🔎 Wake heard — capturing the question (camera stays off while listening)")
    state = .heardWake
    if settings.playEarcon { AudioServicesPlaySystemSound(1113) }
  }

  private func wakeCancelled() {
    if captureStarted { glasses.stopCamera(); captureStarted = false }
    if punchListActive {
      state = .listening
      return
    }
    note("Heard the wake word but no question followed.")
    state = .listening
  }

  private func questionHeard(_ question: String) {
    note("🔎 Question captured (\(question.count) characters) — pausing the mic to answer")
    listener.stop()
    if punchListActive {
      sessionTask = Task { await handlePunchUtterance(question) }
      return
    }
    if let msg = AssistantIntent.tellJBText(from: question) {
      sessionTask = Task { await sendToJBAndResume(msg.isEmpty ? question : msg) }
      return
    }
    let command = PunchCommandParser.classify(question)
    if case .start(let title) = command {
      resumeWakeWordAfterPunch = true
      sessionTask = Task { await beginPunchList(title: title) }
      return
    }
    sessionTask = Task { await answer(question: question) }
  }

  private func answer(question: String) async {
    state = .thinking
    lastQuestion = question
    lastQuestionLanguage = detectLanguage(question)
    note("Q: \(question)")

    let lower = question.lowercased()
    let forgetPhrases = ["forget that", "new conversation", "start over", "clear memory",
                         "olvida eso", "nueva conversación", "nueva conversacion", "empezar de nuevo", "borrar la memoria"]
    if forgetPhrases.contains(where: { lower.contains($0) }) {
      history.clear()
      await speakAndResume("Okay, starting fresh.")
      return
    }

    if let msg = AssistantIntent.tellJBText(from: question) {
      await sendToJBAndResume(msg.isEmpty ? question : msg)
      return
    }
    if settings.sendNonTrivialToJB, AssistantIntent.isNonTrivial(question) {
      await sendToJBAndResume(question)
      return
    }

    // The mic is already stopped. Take the photo now (only when the question is about what the user sees,
    // or "Always include a photo" is on), stop the camera, THEN call the AI.
    var jpeg: Data?
    if settings.includePhoto, settings.alwaysIncludePhoto || PhotoCue.needsPhoto(question) {
      jpeg = await grabPhoto(reason: "question needs a photo")
    } else if settings.includePhoto {
      note("🔎 Camera: skipped — the question doesn't look like it needs a photo")
    }
    if let jpeg, let img = UIImage(data: jpeg) { lastImage = img }

    history.maxTurns = max(0, settings.rememberTurns * 2)
    let cfg = settings.activeConfig
    do {
      let answer = try await client.ask(
        config: cfg,
        systemPrompt: LanguagePrompt.withDirective(settings.systemPrompt),
        history: history.recent(),
        question: question,
        imageJPEG: jpeg,
        imageDetail: settings.imageDetail)
      guard !Task.isCancelled else { return }
      lastAnswer = answer
      note("\(cfg.provider.shortName): \(answer)")
      if history.maxTurns > 0 { history.add(question: question, answer: answer) }
      keyNotice = nil
      rejectedKeyFingerprint = nil
      await speakAndResume(answer)
    } catch {
      if await handleKeyRejection(error, provider: cfg.provider) { return }
      note("Error: \(error.localizedDescription)")
      lastAnswer = error.localizedDescription
      await speakAndResume("Sorry, I couldn't get an answer. \(shortSpokenError(error))")
    }
  }

  /// A rejected key ("Incorrect API key", 401/403): show one clear status line and speak a short message
  /// once per key — never the raw error. Returns true when it handled the error (and resumed listening).
  private func handleKeyRejection(_ error: Error, provider: AIProvider) async -> Bool {
    guard let e = error as? ChatClientError, case .http(let status, let message) = e,
          APIKeyProblem.isKeyRejection(status: status, message: message) else { return false }
    let name = provider.shortName
    let line = APIKeyProblem.statusLine(provider: name)
    keyNotice = line
    lastAnswer = line
    note("🔎 \(name) API returned HTTP \(status): key rejected — \(line)")
    let fingerprint = (KeychainStore.get(account: provider.keychainAccount) ?? "").hashValue
    if fingerprint != rejectedKeyFingerprint {
      rejectedKeyFingerprint = fingerprint
      await speakAndResume(APIKeyProblem.spokenLine(provider: name))
    } else {
      await speakAndResume("")     // already told them for this key; just keep listening
    }
    return true
  }

  /// Starts the glasses camera, waits up to ~4 s for the first frame, stops it. Only ever runs with the
  /// microphone / speech recognition stopped (they starve each other on the Bluetooth link).
  private func grabPhoto(reason: String) async -> Data? {
    if listener.phase != .stopped { listener.stop() }
    guard glasses.isRegistered else {
      note("🔎 Camera: skipped — glasses aren't connected via Meta AI")
      return nil
    }
    let t0 = Date()
    note("🔎 Camera: grabbing a photo (\(reason)), mic paused")
    await glasses.beginCapture()
    let jpeg = await glasses.endCapture(waitForFirstFrame: 4.0)
    note("🔎 Camera: done in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s — \(jpeg == nil ? "continuing without a photo" : "photo attached")")
    return jpeg
  }

  private func shortSpokenError(_ error: Error) -> String {
    if let e = error as? ChatClientError {
      switch e {
      case .missingKey: return "The API key is missing."
      case .http(let s, _) where s == 401 || s == 403: return "The API key was rejected."
      case .http(let s, _) where s == 404: return "Check the model name in settings."
      case .http(let s, _) where s == 429: return "The account may be out of credit."
      case .network: return "I couldn't reach the internet."
      default: break
      }
    }
    return "Please try again."
  }

  private func speakAndResume(_ text: String) async {
    await speak(text)
    guard !Task.isCancelled, !audioInterrupted, state == .speaking else { return }
    if !resumeListening {
      glasses.stopCamera()
      AudioRoute.deactivate()
      state = .off
      return
    }
    try? await Task.sleep(nanoseconds: 600_000_000)
    await startListening(mode: punchListActive ? .utterance : .wakeWord)
  }

  private func speak(_ text: String) async {
    if audioInterrupted { return }
    state = .speaking
    do { try AudioRoute.configure(allowPhoneFallback: settings.allowPhoneMic) } catch { note(error.localizedDescription) }
    let xaiKey = KeychainStore.get(account: AIProvider.xai.keychainAccount)
    // Speak each reply in the language it is written in (Grok TTS `language` + iPhone voice fallback).
    let language = detectLanguage(text) ?? lastQuestionLanguage
    await speaker.speak(text, settings: settings, xaiAPIKey: xaiKey, languageCode: language)
  }

  /// NLLanguageRecognizer (constrained to English/Spanish in bilingual mode). nil if it can't tell.
  private func detectLanguage(_ text: String) -> String? {
    LanguageDetector.detect(text, constrainedToEnglishSpanish: ListeningLanguage.isBilingual(settings.localeID))
  }

  // MARK: - Punch list

  private func beginPunchList(title: String?) async {
    settings = AppSettings.load()
    state = .starting
    // Allow the screen to lock; the audio session + `audio` background mode keep the mic alive.
    UIApplication.shared.isIdleTimerDisabled = false
    await warmUpGlasses()

    let now = Date()
    var list = PunchList(title: title.flatMap(PunchItem.cleanTag) ?? PunchList.defaultTitle(startedAt: now), startedAt: now)
    do { try store.save(list) } catch { fail("Couldn't save the punch list: \(error.localizedDescription)"); return }
    currentList = list
    lists.insert(list, at: 0)
    punchListActive = true
    punchStartedAt = now
    startPunchTimer()
    note("Punch list started: \(list.title)")

    if listener.phase == .stopped {
      await startListening(mode: .utterance)
    } else {
      listener.setMode(.utterance)
      state = .listening
    }
    if case .failed = state { return }

    let keyNote = settings.activeConfig.apiKey?.isEmpty != false
      ? " No API key is saved, so I'll store the raw notes and you can fill in the details later."
      : ""
    let phrase = settings.requireWakePhrase ? "Say “\(settings.wakePhrase)”, then " : "Say "
    await speak("Punch list started. \(phrase)the controller, station and the problem. You can name the site by saying “site”, then the property. When you're finished, say “done” to send it to JB. I'll remember the controller until you change it.\(keyNote)")
    guard !Task.isCancelled, punchListActive else { return }
    try? await Task.sleep(nanoseconds: 600_000_000)
    if listener.phase == .stopped { await startListening(mode: .utterance) }
    else { state = .listening }
  }

  private func handlePunchUtterance(_ utterance: String) async {
    var spoken = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
    if settings.requireWakePhrase {
      spoken = WakeWordMatcher(phrase: settings.wakePhrase).strippingPrefix(spoken)
    }
    lastQuestion = spoken
    if spoken.isEmpty {
      discardCapture()
      await resumePunchListening()
      return
    }

    switch PunchCommandParser.classify(spoken) {
    case .start:
      discardCapture()
      await speakAndResumePunch("Already in a punch list. Just describe the next problem.")
    case .stop:
      discardCapture()
      await finishPunchList(spoken: punchStopSummary(), resumeWakeWord: resumeWakeWordAfterPunch)
    case .done:
      discardCapture()
      await finishAndSendPunchList()
    case .setSite(let name):
      discardCapture()
      await applySite(name, speak: true)
    case .undoLast:
      discardCapture()
      await undoLastItemAndSpeak()
    case .setController(let name):
      discardCapture()
      if var list = currentList {
        list.currentController = name
        try? store.save(list)
        currentList = list
        reloadLists()
        note("Current controller: \(name)")
      }
      await speakAndResumePunch("Okay, controller \(name).")
    case .item(let text):
      await capturePunchItem(text)
    }
  }

  private func capturePunchItem(_ transcript: String) async {
    state = .thinking
    // Description first (already spoken, mic paused), THEN the photo.
    var jpeg: Data?
    if settings.includePhoto {
      jpeg = await grabPhoto(reason: "punch-list item")
      if jpeg == nil { note("No camera frame arrived - saving the item without a photo.") }
    }
    if let jpeg, let img = UIImage(data: jpeg) { lastImage = img }

    guard var list = currentList else {
      await speakAndResumePunch("I lost the punch list. Please start it again.")
      return
    }

    var extraction = PunchFieldParser.parseTranscript(transcript)
    var status = PunchItem.Status.pendingAI
    var aiError: String? = "Not sent yet"
    let cfg = settings.activeConfig
    if cfg.apiKey?.isEmpty != false {
      aiError = "No API key saved"
    } else {
      do {
        let raw = try await client.ask(
          config: cfg,
          systemPrompt: PunchFieldParser.systemPrompt,
          history: [],
          question: transcript,
          imageJPEG: jpeg,
          imageDetail: settings.imageDetail)
        if let ai = PunchFieldParser.parseAIResponse(raw) {
          extraction = PunchFieldParser.merged(ai: ai, transcript: transcript)
          status = .complete
          aiError = nil
        } else {
          extraction = PunchFieldParser.merged(ai: nil, transcript: transcript)
          aiError = "Couldn't read the AI reply; kept the spoken words"
          note("AI reply wasn't usable JSON: \(raw.prefix(180))")
        }
      } catch {
        extraction = PunchFieldParser.parseTranscript(transcript)
        if let e = error as? ChatClientError, case .http(let st, let msg) = e, APIKeyProblem.isKeyRejection(status: st, message: msg) {
          keyNotice = APIKeyProblem.statusLine(provider: cfg.provider.shortName)
          aiError = keyNotice
          note("🔎 \(cfg.provider.shortName) key rejected (HTTP \(st)) — saved the raw note; details can be filled in later")
        } else {
          aiError = error.localizedDescription
          note("AI failed, saved raw note: \(error.localizedDescription)")
        }
      }
    }

    let resolved = extraction.resolved(currentController: list.currentController)
    extraction = resolved.extraction
    list.currentController = resolved.newCurrent

    if extraction.isControllerOnly, let name = extraction.controller {
      list.currentController = name
      try? store.save(list)
      currentList = list
      reloadLists()
      await speakAndResumePunch("Okay, controller \(name).")
      return
    }

    let description = extraction.description.isEmpty ? transcript : extraction.description
    let draft = PunchItem(
      number: list.nextNumber,
      controller: extraction.controller,
      station: extraction.station,
      description: description,
      rawTranscript: transcript,
      status: status,
      aiError: aiError)
    do {
      let saved = try store.addItem(draft, photos: jpeg.map { [$0] } ?? [], to: &list)
      currentList = list
      reloadLists()
      note("Item \(saved.number): \(saved.summary)")
      var line = "Got it, item \(saved.number)."
      if status == .pendingAI { line = "Saved item \(saved.number). I'll fill in the details later." }
      else if saved.controller == nil { line += " I didn't catch a controller." }
      await speakAndResumePunch(line)
    } catch {
      note("Couldn't save item: \(error.localizedDescription)")
      await speakAndResumePunch("I heard you, but I couldn't save that item.")
    }

    if shouldAutoStop() {
      await finishPunchList(spoken: punchStopSummary(auto: true), resumeWakeWord: resumeWakeWordAfterPunch)
    }
  }

  private func undoLastItemAndSpeak() async {
    guard var list = currentList else {
      await speakAndResumePunch("Nothing to undo.")
      return
    }
    do {
      if let removed = try store.removeLastItem(from: &list) {
        currentList = list
        reloadLists()
        note("Undid item \(removed.number)")
        await speakAndResumePunch("Removed item \(removed.number).")
      } else {
        currentList = list
        await speakAndResumePunch("Nothing to undo.")
      }
    } catch {
      await speakAndResumePunch("I couldn't undo that.")
    }
  }

  private func retryPendingItems(listID: UUID) async {
    guard var list = lists.first(where: { $0.id == listID }) else { return }
    let pending = list.items.filter { $0.status == .pendingAI }
    guard !pending.isEmpty else { return }
    let cfg = settings.activeConfig
    if cfg.apiKey?.isEmpty != false {
      note("Can't fill in details — no API key saved.")
      return
    }
    note("Filling in \(pending.count) pending item(s)…")
    for var item in pending {
      let jpeg: Data? = item.photoFileNames.first.flatMap { store.photoData(listID: list.id, fileName: $0) }
      do {
        let raw = try await client.ask(
          config: cfg,
          systemPrompt: PunchFieldParser.systemPrompt,
          history: [],
          question: item.rawTranscript,
          imageJPEG: jpeg,
          imageDetail: AppSettings.load().imageDetail)
        let extracted = PunchFieldParser.merged(ai: PunchFieldParser.parseAIResponse(raw), transcript: item.rawTranscript)
          .resolved(currentController: item.controller ?? list.currentController).extraction
        item.controller = extracted.controller
        item.station = extracted.station
        item.description = extracted.description.isEmpty ? item.description : extracted.description
        item.status = .complete
        item.aiError = nil
        _ = try store.updateItem(item, in: &list)
        note("Filled in item \(item.number): \(item.summary)")
      } catch {
        item.aiError = error.localizedDescription
        _ = try? store.updateItem(item, in: &list)
        note("Still pending item \(item.number): \(error.localizedDescription)")
      }
    }
    if currentList?.id == list.id { currentList = list }
    reloadLists()
  }

  private func finishPunchList(spoken: String, resumeWakeWord: Bool) async {
    punchTimerTask?.cancel()
    punchTimerTask = nil
    punchListActive = false
    punchStartedAt = nil
    if var list = currentList {
      try? store.end(&list)
      currentList = list
    }
    reloadLists()
    discardCapture()
    listener.stop()
    speaker.stop()
    note(spoken)
    await speak(spoken)
    if resumeWakeWord, resumeListening {
      try? await Task.sleep(nanoseconds: 600_000_000)
      UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake
      await startListening(mode: .wakeWord)
    } else {
      AudioRoute.deactivate()
      UIApplication.shared.isIdleTimerDisabled = false
      state = .off
    }
  }

  private func speakAndResumePunch(_ text: String) async {
    await speak(text)
    guard !Task.isCancelled, !audioInterrupted, punchListActive else { return }
    if shouldAutoStop() {
      await finishPunchList(spoken: punchStopSummary(auto: true), resumeWakeWord: resumeWakeWordAfterPunch)
      return
    }
    await resumePunchListening()
  }

  private func resumePunchListening() async {
    try? await Task.sleep(nanoseconds: 600_000_000)
    guard punchListActive, !Task.isCancelled else { return }
    if listener.phase == .stopped { await startListening(mode: .utterance) }
    else { listener.setMode(.utterance); state = .listening }
  }

  private func startPunchTimer() {
    punchTimerTask?.cancel()
    punchTimerTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        guard let self, self.punchListActive else { return }
        // Publish elapsed by nudging a published date (views also use TimelineView).
        self.objectWillChange.send()
        if self.shouldAutoStop(), self.state == .listening {
          await self.finishPunchList(spoken: self.punchStopSummary(auto: true), resumeWakeWord: self.resumeWakeWordAfterPunch)
          return
        }
      }
    }
  }

  private func shouldAutoStop() -> Bool {
    guard punchListActive, let start = punchStartedAt else { return false }
    let minutes = max(1, settings.punchListAutoStopMinutes)
    return Date().timeIntervalSince(start) >= TimeInterval(minutes * 60)
  }

  private func punchStopSummary(auto: Bool = false) -> String {
    let n = currentList?.items.count ?? 0
    let items = n == 1 ? "1 item saved" : "\(n) items saved"
    if auto { return "\(settings.punchListAutoStopMinutes) minutes is up. Punch list stopped. \(items)." }
    return "Punch list stopped. \(items)."
  }

  private func discardCapture() {
    if captureStarted || glasses.streamState != .stopped { glasses.stopCamera() }
    captureStarted = false
  }

  private func teardownListening(idleTimer: Bool) {
    sessionTask?.cancel()
    punchTimerTask?.cancel()
    punchTimerTask = nil
    speaker.stop()
    listener.stop()
    glasses.stopCamera()
    captureStarted = false
    AudioRoute.deactivate()
    if idleTimer { UIApplication.shared.isIdleTimerDisabled = false }
  }

  private func fail(_ message: String) {
    note("⚠️ \(message)")
    if punchListActive {
      // Don't throw away a list in progress — end it and surface the error.
      if var list = currentList { try? store.end(&list); currentList = list }
      punchListActive = false
      punchStartedAt = nil
      reloadLists()
    }
    teardownListening(idleTimer: true)
    state = .failed(message)
  }

  private func note(_ text: String) {
    log.insert(LogEntry(text: text), at: 0)
    if log.count > 150 { log.removeLast(log.count - 150) }
  }

  // MARK: - Send to JB

  private func sendToJBAndResume(_ text: String) async {
    let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if body.isEmpty {
      await speakAndResume("What should I tell JB?")
      return
    }
    lastQuestion = body
    do {
      _ = try await jb.sendCommand(text: body)
      note("Sent to JB: \(body)")
      await speakAndResume("Sent to JB.")
    } catch {
      note("Couldn't send to JB: \(error.localizedDescription)")
      await speakAndResume(error.localizedDescription)
    }
  }

  private func applySite(_ name: String, speak: Bool) async {
    let cleaned = PunchItem.cleanTag(name)
    guard let cleaned else {
      if speak { await speakAndResumePunch("I didn't catch the site name.") }
      return
    }
    if var list = currentList {
      list.site = cleaned
      try? store.save(list)
      currentList = list
      reloadLists()
    }
    note("Site: \(cleaned)")
    if speak { await speakAndResumePunch("Okay, site \(cleaned).") }
  }

  private func finishAndSendPunchList() async {
    guard punchListActive || currentList != nil else {
      await speakAndResume("There's no punch list to send.")
      return
    }
    if punchListActive {
      punchTimerTask?.cancel()
      punchTimerTask = nil
      punchListActive = false
      punchStartedAt = nil
    }
    discardCapture()
    listener.stop()
    speaker.stop()
    guard var list = currentList else {
      await speakAndResume("I lost the punch list.")
      return
    }
    list.endedAt = list.endedAt ?? Date()
    list.uploadStatus = .pending
    list.uploadError = nil
    try? store.save(list)
    currentList = list
    reloadLists()
    note("Punch list ended, sending \(list.items.count) items to JB.")
    await uploadListAndNotify(list, speakResult: true)
    if resumeWakeWordAfterPunch, resumeListening, !audioInterrupted {
      try? await Task.sleep(nanoseconds: 600_000_000)
      UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake
      await startListening(mode: .wakeWord)
    } else if !audioInterrupted {
      AudioRoute.deactivate()
      UIApplication.shared.isIdleTimerDisabled = false
      if case .paused = state { } else { state = .off }
    }
  }

  private func uploadListAndNotify(_ list: PunchList, speakResult: Bool = true) async {
    var list = list
    do {
      let path = try await jb.uploadPunchList(list) { id, name in
        self.store.photoData(listID: id, fileName: name)
      }
      list.uploadStatus = .uploaded
      list.remotePath = path
      list.uploadError = nil
      try? store.save(list)
      currentList = list
      reloadLists()
      do {
        _ = try await jb.sendPunchListNotice(path: path, itemCount: list.items.count, site: list.site)
      } catch {
        note("Uploaded the list, but the JB webhook failed: \(error.localizedDescription)")
      }
      let n = list.items.count
      let spoken = n == 1 ? "Sent 1 item to JB." : "Sent \(n) items to JB."
      note(spoken + " \(path)")
      if speakResult { await speak(spoken) }
    } catch {
      list.uploadStatus = .pending
      list.uploadError = error.localizedDescription
      try? store.save(list)
      currentList = list
      reloadLists()
      note("Upload pending: \(error.localizedDescription)")
      if speakResult {
        await speak("I couldn't send the punch list yet. I'll retry when you're back online. Nothing was deleted.")
      }
    }
  }

  private func retryPendingUploads(speakResult: Bool) async {
    reloadLists()
    let due = lists.filter { $0.needsUpload }
    for list in due {
      await uploadListAndNotify(list, speakResult: speakResult)
    }
  }

  private func speakNewJBReplies() async {
    let delivered = await jb.pollOnce()
    for item in delivered {
      if audioInterrupted { break }
      note("JB reply: \(item.text)")
      lastAnswer = item.text
      await speak(item.text)
    }
  }

  // MARK: - Phone call / audio interruptions

  private func observeAudioSession() {
    let nc = NotificationCenter.default
    let session = AVAudioSession.sharedInstance()
    audioObservers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
      guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
      Task { @MainActor in
        if type == .began { self?.handleInterruptionBegan() }
        else if type == .ended { self?.handleInterruptionEnded() }
      }
    })
  }

  private func handleInterruptionBegan() {
    guard state.isRunning || punchListActive else { return }
    if case .paused = state { return }
    audioInterrupted = true
    speaker.stop()
    let partial = listener.partialUtterance
    let midCapture = state == .heardWake || (punchListActive && !partial.isEmpty && listener.phase == .awake)
    listener.stop()
    if punchListActive {
      if var list = currentList {
        try? store.save(list)
        currentList = list
      }
      if midCapture || captureStarted {
        Task { await self.saveInProgressPunchItem(partial) }
      } else {
        glasses.stopCamera()
        captureStarted = false
      }
    } else if captureStarted {
      glasses.stopCamera()
      captureStarted = false
    }
    state = .paused("Paused - phone call")
    note("Paused — phone call. Punch list and saved items are safe.")
  }

  private func saveInProgressPunchItem(_ partial: String) async {
    var jpeg: Data?
    if captureStarted || glasses.streamState != .stopped {
      jpeg = await glasses.endCapture()
    }
    captureStarted = false
    let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
    guard var list = currentList else { return }
    if text.isEmpty && jpeg == nil { return }
    let spoken = text.isEmpty ? "Interrupted before the note was finished." : text
    var extraction = PunchFieldParser.parseTranscript(spoken)
    let resolved = extraction.resolved(currentController: list.currentController)
    extraction = resolved.extraction
    list.currentController = resolved.newCurrent
    let draft = PunchItem(
      number: list.nextNumber,
      controller: extraction.controller,
      station: extraction.station,
      description: extraction.description.isEmpty ? spoken : extraction.description,
      rawTranscript: spoken,
      status: .pendingAI,
      aiError: "Saved during a phone call"
    )
    do {
      let saved = try store.addItem(draft, photos: jpeg.map { [$0] } ?? [], to: &list)
      currentList = list
      reloadLists()
      note("Saved in-progress item \(saved.number) before pausing.")
    } catch {
      try? store.save(list)
      currentList = list
      note("Couldn't save the in-progress item: \(error.localizedDescription)")
    }
  }

  private func handleInterruptionEnded() {
    var paused = false
    if case .paused = state { paused = true }
    guard audioInterrupted || paused else { return }
    audioInterrupted = false
    // Always resume, even when shouldResume is false — user asked to pick up where they left off.
    sessionTask = Task { await self.resumeAfterInterruption() }
  }

  private func resumeAfterInterruption() async {
    if state == .thinking {
      // An item may still be saving; listening will resume after that path finishes
      // if audioInterrupted is now false.
      return
    }
    do { try AudioRoute.configure(allowPhoneFallback: settings.allowPhoneMic) } catch {
      note(error.localizedDescription)
    }
    let controller = currentList?.currentController
    let cue = controller.map { "Back on, controller \($0)." } ?? "Back on."
    note(cue)
    await speak(cue)
    guard !Task.isCancelled, !audioInterrupted else { return }
    if punchListActive {
      await startListening(mode: .utterance)
    } else if resumeListening {
      await startListening(mode: .wakeWord)
    } else {
      state = .off
    }
  }
}
