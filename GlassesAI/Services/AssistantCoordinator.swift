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

  @Published private(set) var state: State = .off {
    didSet {
      switch state {
      case .listening, .off, .failed:
        endKeepAlive()
        if !queuedReplies.isEmpty { drainReplyQueueSoon() }
      default: break
      }
    }
  }
  @Published private(set) var lastQuestion = ""
  @Published private(set) var lastAnswer = ""
  /// The exact photo sent with the last request (nil = no image was attached).
  @Published private(set) var lastImage: UIImage?
  @Published private(set) var lastImageCaption = ""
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
  private var client = ChatClient()
  private var history = ConversationHistory()
  private var settings = AppSettings.load()
  private var captureStarted = false
  private var resumeListening = true
  private var resumeWakeWordAfterPunch = false
  private var sessionTask: Task<Void, Never>?
  private var punchTimerTask: Task<Void, Never>?
  private var liveSyncTask: Task<Void, Never>?
  private var lastLiveSync: Date?
  private var liveSyncWarnedUnconfigured = false
  private var audioInterrupted = false
  private var audioObservers: [NSObjectProtocol] = []
  private var lastQuestionLanguage: String?
  /// When the current spoken/typed question ended; a camera frame must be captured after this.
  private var questionEndedAt: Date?
  /// True from "Start listening" until the user taps Stop: the app keeps (re)starting wake listening on its own.
  private var wantListening = false
  private var appPhase: ScenePhase = .active
  private var keepAliveTask = UIBackgroundTaskIdentifier.invalid
  private var rejectedKeyFingerprint: Int?
  /// True while a Push-to-Talk ("Talk to Jarvis") single-utterance capture is in progress.
  @Published private(set) var pushToTalkActive = false
  /// True when the current/last captured question came from Push-to-Talk (sent as X-Jarvis-Push-To-Talk).
  private var questionWasPushToTalk = false
  /// Microphone source of the last captured question (glasses / AirPods / iPhone).
  private var lastCaptureSource: JarvisAudioSource = .iphone
  @Published private(set) var audioSourceLabel = ""
  private var pushToTalkTimeout: Task<Void, Never>?
  private var pushToTalkObserver: NSObjectProtocol?
  private var routeGuard: AudioSessionRouteGuard?

  init(glasses: GlassesManager) {
    self.glasses = glasses
    listener.onWake = { [weak self] in self?.wakeHeard() }
    listener.onWakeCancelled = { [weak self] in self?.wakeCancelled() }
    listener.onQuestion = { [weak self] q in self?.questionHeard(q) }
    listener.onProblem = { [weak self] msg in self?.listenerProblem(msg) }
    glasses.onDiagnostic = { [weak self] msg in self?.note("🔎 \(msg)") }
    listener.onDiagnostic = { [weak self] msg in self?.note("🔎 \(msg)") }
    listener.onNotice = { [weak self] msg in
      guard let self else { return }
      if msg != self.listenerNotice, let msg { self.note("ℹ️ \(msg)") }
      self.listenerNotice = msg
    }
    jb.onReplies = { [weak self] items in self?.jbRepliesArrived(items) }
    client.onDiagnostic = { [weak self] msg in self?.note(msg) }
    listener.transcribeBackgroundClip = { [weak self] data, duration in
      guard let self else { return nil }
      return await self.transcribeBackgroundWakeClip(data, duration: duration)
    }
    observeAudioSession()
    routeGuard = AudioSessionRouteGuard(
      allowPhoneFallback: { AppSettings.load().allowPhoneMic },
      isActive: { [weak self] in
        guard let self else { return false }
        return self.wantListening || self.pushToTalkActive || self.punchListActive
      },
      log: { [weak self] msg in self?.note("🔎 " + msg) })
    routeGuard?.start()
    pushToTalkObserver = NotificationCenter.default.addObserver(
      forName: JarvisPushToTalkSignal.notification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.handlePushToTalkSignal() }
    }
    reloadLists()
    if JarvisPushToTalkSignal.pending {
      Task { @MainActor in self.handlePushToTalkSignal() }
    }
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

  private var resumeAfterTraining = false

  /// Stops wake listening so Settings can use the mic to train the wake phrase.
  func pauseForWakeTraining() {
    resumeAfterTraining = wantListening && !punchListActive
    if state.isRunning, !punchListActive {
      wantListening = false
      note("🔎 Listening paused for wake-phrase training")
      teardownListening(idleTimer: true)
      state = .off
    }
  }

  func resumeAfterWakeTraining() {
    guard resumeAfterTraining else { return }
    resumeAfterTraining = false
    start()
  }

  func start() {
    guard !state.isRunning else { return }
    settings = AppSettings.load()
    resumeListening = true
    resumeWakeWordAfterPunch = false
    wantListening = true
    UserDefaults.standard.set(true, forKey: Keys.alwaysListening)
    state = .starting
    UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake
    sessionTask = Task {
      await warmUpGlasses()
      await startListening(mode: .wakeWord)
    }
  }

  func stop() {
    wantListening = false
    UserDefaults.standard.set(false, forKey: Keys.alwaysListening)
    pushToTalkActive = false
    pushToTalkTimeout?.cancel()
    note("🔎 Listening stopped — you tapped Stop")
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
    if phase != appPhase {
      let name = phase == .active ? "foreground" : phase == .background ? "background" : "inactive"
      note("🔎 App \(name) — state: \(state.label)\(state.isRunning ? ", mic \(listener.phase == .stopped ? "stopped" : "running")" : "")")
      // While the mic/engine is running, UIBackgroundModes:audio + playAndRecord keep the
      // app alive. A beginBackgroundTask here would expire in ~30 s and look like a suspend.
      if phase != .active { liveSyncIfDue(force: true, reason: "app left the foreground") }
    }
    appPhase = phase
    if state.isRunning || punchListActive || listener.phase != .stopped {
      listener.setSceneInactive(phase != .active, label: phase == .active ? "foreground" : phase == .background ? "background" : "inactive")
    }
    if phase == .active, wantListening, !punchListActive, state.isFailed, sessionTask == nil || sessionTask?.isCancelled == true {
      note("🔎 Back in the foreground after listening failed — restarting")
      state = .starting
      sessionTask = Task { await startListening(mode: .wakeWord) }
    }
    if phase == .active {
      handlePushToTalkSignal()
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
        if state == .listening { listener.stop(reason: "typed question") }
        await handlePunchUtterance(q)
      }
      return
    }
    guard state == .off || state == .listening else { return }
    settings = AppSettings.load()
    resumeListening = (state == .listening)
    questionEndedAt = Date()
    sessionTask = Task {
      if state == .listening { listener.stop(reason: "typed question") }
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

  private enum StartOutcome { case started, fatal, retry(String) }

  /// Starts listening and, if the audio system isn't ready (common right after a lock, a call, or when starting
  /// from the background), keeps retrying for about a minute instead of giving up on the first error.
  private func startListening(mode: WakeWordListener.ListenMode) async {
    let maxAttempts = 12
    for attempt in 1...maxAttempts {
      guard !Task.isCancelled else { return }
      switch await startListeningOnce(mode: mode) {
      case .started, .fatal:
        return
      case .retry(let why):
        if attempt == maxAttempts {
          fail("Couldn't restart listening: \(why)")
          return
        }
        let delay = min(5, 1 + attempt)
        note("🔎 Couldn't (re)start listening — \(why). App is \(appPhase == .active ? "in the foreground" : "in the background"). Retry \(attempt)/\(maxAttempts - 1) in \(delay) s")
        try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
      }
    }
  }

  private func startListeningOnce(mode: WakeWordListener.ListenMode) async -> StartOutcome {
    guard !Task.isCancelled else { return .fatal }
    settings = AppSettings.load()
    // Punch list can run offline (items saved as pending). Wake-word Q&A needs a key.
    if mode == .wakeWord {
      let cfg = settings.activeConfig
      if cfg.apiKey?.isEmpty != false {
        fail("No \(settings.provider.shortName) API key saved. Open Settings and add one.")
        return .fatal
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
        requireWakePhrase: settings.requireWakePhrase,
        learnedNames: LearnedWakeAliasStore.names(for: settings.wakePhrase)))
      state = .listening
      if mode == .utterance {
        let hint = settings.requireWakePhrase ? " — say “\(settings.wakePhrase)”, then the note" : ""
        note("Punch list listening\(hint) — \(listener.routeSummary) • \(listener.recognizerSummary)")
      } else if settings.requireWakePhrase {
        note("Listening for “\(settings.wakePhrase)” — \(listener.routeSummary) • \(listener.recognizerSummary)")
      } else {
        note("Listening (no wake phrase) — \(listener.routeSummary)")
      }
      return .started
    } catch {
      // Permissions / empty wake phrase / no recognizer can't fix themselves; audio-route problems usually can.
      if let le = error as? WakeWordListener.ListenerError {
        if case .noAudioInput = le { return .retry(error.localizedDescription) }
        fail(error.localizedDescription)
        return .fatal
      }
      return .retry(error.localizedDescription)
    }
  }

  /// The listener gave up (mic couldn't restart, recognition kept failing). In wake mode that is not a reason to
  /// stop for good: log it and try again.
  private func listenerProblem(_ message: String) {
    guard wantListening, !punchListActive else { fail(message); return }
    note("🔎 Listening stopped — \(message). App is \(appPhase == .active ? "in the foreground" : "in the background"); restarting")
    sessionTask?.cancel()
    listener.stop(reason: "listener problem: \(message)")
    state = .starting
    sessionTask = Task { await startListening(mode: .wakeWord) }
  }

  // MARK: - Background keep-alive

  /// Holds a background-task assertion while a question is being answered (mic stopped, network call,
  /// speaking, restarting the mic) so iOS doesn't suspend the app between "question heard" and "listening again".
  private func beginKeepAlive(_ why: String) {
    guard keepAliveTask == .invalid else { return }
    keepAliveTask = UIApplication.shared.beginBackgroundTask(withName: "glasses-ai-\(why)") { [weak self] in
      Task { @MainActor in
        self?.note("🔎 iOS is about to suspend the app while it was \(why) (background time ran out)")
        self?.endKeepAlive()
      }
    }
  }

  private func endKeepAlive() {
    guard keepAliveTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(keepAliveTask)
    keepAliveTask = .invalid
  }

  private func wakeHeard() {
    // The camera is NOT started here: a Bluetooth Classic stream starves the glasses' HFP mic, so the
    // question is captured first with the mic untouched. The photo (if wanted) is taken after the question ends.
    note("🔎 Wake heard — capturing the question (camera stays off while listening)")
    state = .heardWake
    if settings.playEarcon {
      logAudioRoute("listening chime")
      Earcon.playListening()
    }
  }

  private func wakeCancelled() {
    if captureStarted { glasses.stopCamera(); captureStarted = false }
    if pushToTalkActive {
      pushToTalkActive = false
      note("Push-to-Talk: nothing was said.")
      Task { await self.resumeAfterTurn() }
      return
    }
    if punchListActive {
      state = .listening
      return
    }
    note("Heard the wake word but no question followed.")
    state = .listening
  }

  private func questionHeard(_ raw: String) {
    questionEndedAt = Date()
    lastCaptureSource = AudioRoute.currentSource()
    questionWasPushToTalk = pushToTalkActive
    pushToTalkTimeout?.cancel()
    let audio = listener.takeQuestionAudio()
    beginKeepAlive("answering")
    listener.stop(reason: "question captured, answering (it listens again afterwards)")
    sessionTask = Task { await self.finalizeAndHandle(raw, audio: audio) }
  }

  /// Strips the wake phrase, optionally re-transcribes with Grok STT, and drops questions that are too short or garbled.
  private func finalizeAndHandle(_ raw: String, audio: (data: Data, duration: Double)?) async {
    settings = AppSettings.load()

    if !punchListActive, let audio, settings.jarvisBridgeActive {
      if await tryJarvisBridge(audio: audio, pushToTalk: questionWasPushToTalk) { return }
    } else if !punchListActive, pushToTalkActive, audio == nil {
      pushToTalkActive = false
    }

    var question = WakeDetection.strip(raw, configuredPhrase: settings.wakePhrase, learnedNames: LearnedWakeAliasStore.names(for: settings.wakePhrase))
    if let audio, settings.transcribeWithGrok,
       let key = KeychainStore.get(account: AIProvider.xai.keychainAccount), !key.isEmpty {
      note(String(format: "🔎 Transcribing %.1f s of question audio with Grok STT…", audio.duration))
      let lang = lastQuestionLanguage ?? ListeningLanguage.languageCode(of: settings.localeID)
      if let result = await GrokSTT.transcribe(wav: audio.data, language: lang, apiKey: key,
                                              extraKeyterms: WakeVariants.contextualStrings(for: settings.wakePhrase, learnedNames: LearnedWakeAliasStore.names(for: settings.wakePhrase))) {
        let stripped = WakeDetection.strip(result.text, configuredPhrase: settings.wakePhrase, learnedNames: LearnedWakeAliasStore.names(for: settings.wakePhrase))
        note("🔎 Grok STT: \(GrokTranscription.costSummary(duration: result.duration > 0 ? result.duration : audio.duration)) — “\(stripped.prefix(80))”")
        if !QuestionQuality.isTooShort(stripped) {
          question = stripped
        } else if QuestionQuality.isTooShort(question) {
          question = stripped
        } else {
          note("🔎 Grok STT was too short — keeping the on-device transcript")
        }
      } else {
        note("🔎 Grok STT failed or timed out — using the on-device transcript")
      }
    }
    question = question.trimmingCharacters(in: .whitespacesAndNewlines)
    note("🔎 Question captured (\(question.count) characters): “\(question.prefix(80))”")


    if !punchListActive, QuestionQuality.isTooShort(question) {
      let line = QuestionQuality.didntCatchLine(language: detectLanguage(question) ?? lastQuestionLanguage)
      note("🔎 Question too short or garbled (“\(question)”) — not sending to Grok")
      lastQuestion = question
      lastAnswer = line
      await speakAndResume(line)
      return
    }

    if punchListActive {
      await handlePunchUtterance(question)
      return
    }
    if let msg = AssistantIntent.tellJBText(from: question) {
      await sendToJBAndResume(msg.isEmpty ? question : msg)
      return
    }
    let command = PunchCommandParser.classify(question)
    if case .start(let title) = command {
      resumeWakeWordAfterPunch = true
      await beginPunchList(title: title)
      return
    }
    await answer(question: question)
  }

  private func answer(question originalQuestion: String) async {
    var question = originalQuestion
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

    // Work questions (his schedule, email, sites, controllers, meters, punch lists…) go to JB; "Ask Grok" stays here.
    switch WorkRouter.decide(question, workRoutingEnabled: settings.routeWorkToJB) {
    case .grok(let q):
      if q != question { note("🔎 Routing: “Ask Grok” — staying with Grok"); question = q; lastQuestion = q }
    case .jb(let explicit, let reason):
      if explicit {
        let msg = AssistantIntent.tellJBText(from: question) ?? ""
        await sendToJBAndResume(msg.isEmpty ? question : msg)
      } else {
        await routeToJB(question, reason: reason)
      }
      return
    case .unsure:
      let isWork = await classifyWork(question)
      if isWork {
        await routeToJB(question, reason: "classifier said it needs your own data")
        return
      }
      note("🔎 Routing: not a work question — Grok answers")
    }
    if let msg = AssistantIntent.tellJBText(from: question) {
      await sendToJBAndResume(msg.isEmpty ? question : msg)
      return
    }
    if settings.sendNonTrivialToJB, AssistantIntent.isNonTrivial(question) {
      await sendToJBAndResume(question)
      return
    }

    // The mic is already stopped. Take a FRESH photo now (only when the question is about what the user sees,
    // or "Always include a photo" is on), stop the camera, THEN call the AI. Nothing from an earlier request
    // (or from the punch list) is ever reused.
    var questionEnded = questionEndedAt ?? Date()
    if Date().timeIntervalSince(questionEnded) > 120 { questionEnded = Date() }
    lastImage = nil
    lastImageCaption = "No photo sent"
    let visual = PhotoCue.needsPhoto(question)
    var jpeg: Data?
    var photoNote = ""
    var verdict = FrameVerdict.noFrame
    if settings.includePhoto, settings.alwaysIncludePhoto || visual {
      let r = await grabPhoto(reason: "question needs a photo", notBefore: questionEnded)
      jpeg = r.jpeg
      verdict = r.verdict
      photoNote = r.description
    } else if settings.includePhoto {
      note("🔎 Camera: skipped — the question doesn't look like it needs a photo")
    }

    // A "look at this" question with no usable fresh frame must NOT go to the AI: it would invent a scene.
    if visual, settings.includePhoto, jpeg == nil {
      let line = ImageGuard.noPictureLine(language: lastQuestionLanguage ?? detectLanguage(question))
      note("🔎 Request NOT sent to \(settings.activeConfig.provider.shortName): visual question but no valid fresh frame (\(verdict.logText))")
      lastAnswer = line
      await speakAndResume(line)
      return
    }
    if let jpeg, let img = UIImage(data: jpeg) {
      lastImage = img
      lastImageCaption = "Photo sent: \(photoNote)"
    }
    let hasImage = jpeg != nil
    note("🔎 Request: image \(hasImage ? "attached (\(jpeg!.count / 1024) KB, " + photoNote + ")" : "NOT attached")")

    history.maxTurns = max(0, settings.rememberTurns * 2)
    let cfg = settings.activeConfig
    var prompt = ImageGuard.adding(
      to: TimeContext.addingTo(LanguagePrompt.withDirective(settings.systemPrompt)), hasImage: hasImage)
    let searchBudget = SearchBudgetStore.load()
    let dayKey = SearchBudget.dayKey()
    var useSearch = settings.searchWeb && cfg.provider == .xai
    if useSearch, !searchBudget.allowsSearch(on: dayKey) {
      useSearch = false
      note("🔎 Search paused for today — daily cap reached (\(SearchBudget.maxCallsPerDay) searches / \(SearchBudget.maxXPostsPerDay) X posts)")
    }
    if useSearch { prompt = SearchPrompt.adding(to: prompt) }
    do {
      let answer: String
      if useSearch {
        let tools = SearchTools.tools(
          timeZoneID: TimeZone.current.identifier,
          countryCode: Locale.current.region?.identifier)
        let result = try await client.askWithSearch(
          config: cfg, systemPrompt: prompt, history: history.recent(), question: question,
          imageJPEG: jpeg, imageDetail: settings.imageDetail, tools: tools)
        answer = result.text
        if let why = result.fellBackBecause {
          note("🔎 Search request refused (\(why)) — answered without search tools")
        } else if result.usage.usedSearch {
          note("🔎 Searched: \(result.usage.summary)")
          SearchBudgetStore.save(searchBudget.recording(result.usage, on: dayKey))
        } else {
          note("🔎 Search: none needed")
        }
      } else {
        answer = try await client.ask(
          config: cfg, systemPrompt: prompt, history: history.recent(), question: question,
          imageJPEG: jpeg, imageDetail: settings.imageDetail)
      }
      guard !Task.isCancelled else { return }
      lastAnswer = answer
      note("\(cfg.provider.shortName): \(answer)")
      if history.maxTurns > 0 { history.add(question: question, answer: answer, hadPhoto: hasImage) }
      keyNotice = nil
      rejectedKeyFingerprint = nil
      await speakAndResume(answer)
    } catch {
      if await handleKeyRejection(error, provider: cfg.provider) { return }
      if let e = error as? ChatClientError, case .busy = e {
        let line = APIBusy.busyLine(language: lastQuestionLanguage)
        note("🔎 \(cfg.provider.shortName) is at capacity after retries — \(line)")
        lastAnswer = line
        await speakAndResume(line)
        return
      }
      if let e = error as? ChatClientError, case .credit = e {
        let line = APIBusy.creditLine(language: lastQuestionLanguage)
        note("🔎 \(cfg.provider.shortName) billing/credit error — \(line)")
        lastAnswer = line
        await speakAndResume(line)
        return
      }
      let cleaned = APIBusy.stripURLs(error.localizedDescription)
      note("Error: \(cleaned)")
      lastAnswer = cleaned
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

  /// Starts the glasses camera, waits up to ~3 s in total for the first frame, stops it, and validates the frame
  /// (real JPEG, not blank, captured after `notBefore`). Only ever runs with the microphone / speech recognition
  /// stopped (they starve each other on the Bluetooth link). Returns jpeg = nil unless the frame is valid.
  private func grabPhoto(reason: String, notBefore: Date) async -> (jpeg: Data?, verdict: FrameVerdict, description: String) {
    if listener.phase != .stopped { listener.stop(reason: "taking a photo (mic and camera can't run together)") }
    guard glasses.isRegistered else {
      note("🔎 Camera: skipped — glasses aren't connected via Meta AI")
      return (nil, .noFrame, "")
    }
    let t0 = Date()
    note("🔎 Camera: mic just stopped, waiting 0.4 s for the Bluetooth link to settle before opening the stream")
    try? await Task.sleep(nanoseconds: 400_000_000)
    note("🔎 Camera: grabbing a fresh photo (\(reason)), mic paused, up to 5 s (one retry if needed)")
    let frame = await glasses.capturePhoto(totalTimeout: 5.0)
    _ = try? AudioRoute.reassert(allowPhoneFallback: settings.allowPhoneMic, reason: "after camera stream")
    let now = Date()
    let stats = frame.flatMap { FramePixels.stats(of: $0.jpeg) }
    let verdict = FrameCheck.evaluate(frame: frame, questionEndedAt: notBefore, now: now, stats: stats)
    let took = String(format: "%.1f", now.timeIntervalSince(t0))
    guard let frame else {
      note("🔎 Camera: done in \(took) s — \(verdict.logText)")
      return (nil, verdict, "")
    }
    let f = DateFormatter(); f.dateFormat = "h:mm:ss.SSS a"
    let afterQuestion = frame.capturedAt.timeIntervalSince(notBefore)
    var desc = FrameCheck.describe(frame, now: now)
    if let stats { desc += String(format: ", brightness %.0f σ %.0f", stats.mean, stats.stdDev) }
    note("🔎 Frame: captured \(f.string(from: frame.capturedAt)) (\(String(format: "%+.1f", afterQuestion)) s vs question end), \(desc) — \(verdict.isOK ? "accepted" : "REJECTED: " + verdict.logText)")
    return (verdict.isOK ? frame.jpeg : nil, verdict, desc)
  }

  private func shortSpokenError(_ error: Error) -> String {
    if let e = error as? ChatClientError {
      switch e {
      case .missingKey: return "The API key is missing."
      case .http(let s, _) where s == 401 || s == 403: return "The API key was rejected."
      case .http(let s, _) where s == 404: return "Check the model name in settings."
      case .busy: return APIBusy.busyLine(language: lastQuestionLanguage)
      case .credit: return APIBusy.creditLine(language: lastQuestionLanguage)
      case .network: return "I couldn't reach the internet."
      default: break
      }
    }
    return "Please try again."
  }

  private func speakAndResume(_ text: String) async {
    await speak(text)
    guard !Task.isCancelled, !audioInterrupted, state == .speaking else { return }
    if pushToTalkActive || questionWasPushToTalk {
      pushToTalkActive = false
      questionWasPushToTalk = false
      if !JarvisBridge.resumeWakeAfterPushToTalk(alwaysListening: AppSettings.load().alwaysListening) {
        glasses.stopCamera()
        AudioRoute.deactivate()
        state = .off
        note("Push-to-Talk finished — Always-Listening is off, idle (AirPods stay in high-quality playback)")
        return
      }
      resumeListening = true
      wantListening = true
    }
    if !resumeListening {
      glasses.stopCamera()
      AudioRoute.deactivate()
      state = .off
      return
    }
    try? await Task.sleep(nanoseconds: 600_000_000)
    await startListening(mode: punchListActive ? .utterance : .wakeWord)
  }

  private func logAudioRoute(_ why: String) {
    let snap = AudioRoute.prepareForPlayback(allowPhoneFallback: settings.allowPhoneMic)
    note("🔎 Audio out for \(why): \(snap.summary)")
    if snap.reroutedFromSpeaker {
      note("🔎 Audio was going to the phone speaker — rerouted to the glasses")
    } else if snap.outputIsPhoneSpeaker {
      note("🔎 Audio out is the phone speaker (the glasses aren't in the output route)")
    }
  }

  private func speak(_ text: String) async {
    if audioInterrupted { return }
    state = .speaking
    logAudioRoute("TTS")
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
    lastLiveSync = Date()
    liveSyncWarnedUnconfigured = false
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
      let r = await grabPhoto(reason: "punch-list item", notBefore: Date().addingTimeInterval(-1))
      jpeg = r.jpeg
      if jpeg == nil { note("No usable camera frame - saving the item without a photo.") }
    }
    if let jpeg, let img = UIImage(data: jpeg) {
      lastImage = img
      lastImageCaption = "Punch-list photo"
    }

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
    listener.stop(reason: "punch list ended")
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
        self.liveSyncIfDue(force: false, reason: "every \(Int(LiveSyncPolicy.interval)) s")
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
    listener.stop(reason: "stopped / failed (teardown)")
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
    listener.stop(reason: "punch list closed")
    speaker.stop()
    await liveSyncTask?.value            // let an in-flight live batch finish before the final upload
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
      let result = try await jb.uploadPunchList(list) { id, name in
        self.store.photoData(listID: id, fileName: name)
      }
      let path = result.path
      var sync = list.liveSync ?? LiveSyncState()
      sync.folder = String(path.dropFirst("punchlists/".count))
      for (id, name) in result.uploadedPhotos { sync.photos[id.uuidString] = name }
      list.liveSync = sync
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

  // MARK: - Auto-routing to JB

  /// Tiny, cheap yes/no Grok call, only when the keyword rules are unsure. Any failure = "not a work question".
  private func classifyWork(_ question: String) async -> Bool {
    var cfg = settings.activeConfig
    guard cfg.apiKey?.isEmpty == false else { return false }
    cfg.reasoningEffort = cfg.provider == .xai ? "low" : ""
    do {
      let raw = try await client.ask(
        config: cfg, systemPrompt: WorkRouter.classifierPrompt, history: [], question: question,
        imageJPEG: nil, imageDetail: "low", timeout: 6)
      let verdict = WorkRouter.parseClassifier(raw)
      note("🔎 Routing: rules unsure — classifier says \(verdict.map { $0 ? "work (JB)" : "not work" } ?? "unreadable")")
      return verdict ?? false
    } catch {
      note("🔎 Routing: classifier unavailable (\(error.localizedDescription)) — Grok answers")
      return false
    }
  }

  /// Says "Asking JB" right away while the webhook call goes out, then listens again.
  private func routeToJB(_ question: String, reason: String) async {
    let language = lastQuestionLanguage ?? detectLanguage(question)
    let ack = WorkRouter.askingJBLine(language: language)
    note("🔎 Routed to JB (\(reason)): \(question)")
    lastAnswer = ack
    let send = Task { try await self.jb.sendCommand(text: question, routed: "auto") }
    await speak(ack)
    do {
      _ = try await send.value
      note("Sent to JB: \(question)")
      await speakAndResume("")
    } catch {
      note("Couldn't send to JB: \(error.localizedDescription)")
      lastAnswer = error.localizedDescription
      await speakAndResume("I couldn't reach JB. \(error.localizedDescription)")
    }
  }

  // MARK: - JB replies (tone, then speech; never interrupts an active question)

  private var queuedReplies: [JBInboxItem] = []
  private var replyDrainRunning = false

  private func jbRepliesArrived(_ items: [JBInboxItem]) {
    queuedReplies.append(contentsOf: items)
    note("🔎 JB replied (\(items.count)) — will read it when you're not mid-question")
    drainReplyQueueSoon()
  }

  /// Safe moment = wake listening with nothing being said, or the assistant fully idle.
  private var canSpeakReplyNow: Bool {
    if audioInterrupted { return false }
    switch state {
    case .off: return true
    case .listening: return listener.phase == .listening && listener.partialUtterance.isEmpty
    default: return false
    }
  }

  private func drainReplyQueueSoon() {
    guard !queuedReplies.isEmpty, !replyDrainRunning else { return }
    Task { @MainActor in
      // Brief pause so a reply that lands right as a question starts doesn't cut in.
      try? await Task.sleep(nanoseconds: 700_000_000)
      await self.drainReplyQueue()
    }
  }

  private func drainReplyQueue() async {
    guard !replyDrainRunning, !queuedReplies.isEmpty, canSpeakReplyNow else { return }
    replyDrainRunning = true
    defer { replyDrainRunning = false }
    let wasListening = state == .listening
    let mode: WakeWordListener.ListenMode = punchListActive ? .utterance : .wakeWord
    if wasListening { listener.stop(reason: "reading a JB reply aloud (listens again afterwards)") }
    beginKeepAlive("reading a JB reply")
    while !queuedReplies.isEmpty, !audioInterrupted {
      let item = queuedReplies.removeFirst()
      note("JB reply: \(item.text)")
      lastAnswer = "JB: \(item.text)"
      logAudioRoute("JB reply tone")
      state = .speaking
      Earcon.playReply()
      try? await Task.sleep(nanoseconds: 650_000_000)
      await speak(item.text)
    }
    guard !audioInterrupted else { return }
    if wasListening || (wantListening && resumeListening) {
      await startListening(mode: mode)
    } else {
      AudioRoute.deactivate()
      state = .off
    }
  }

  // MARK: - Live punch-list sync

  /// While a punch list is active, push new/changed items (and only NEW photos) to JB every ~90 s and when the app
  /// leaves the foreground. Nothing changed = nothing sent. Failures are logged and retried next cycle (no alerts).
  private func liveSyncIfDue(force: Bool, reason: String) {
    guard punchListActive, liveSyncTask == nil, let list = currentList else { return }
    guard force || LiveSyncPolicy.isDue(now: Date(), lastRun: lastLiveSync) else { return }
    lastLiveSync = Date()
    let plan = LiveBatchPlanner.plan(for: list)
    guard !plan.isEmpty else { return }
    let cfg = JBLinkStore.load()
    guard cfg.githubReady, cfg.webhookReady else {
      if !liveSyncWarnedUnconfigured {
        liveSyncWarnedUnconfigured = true
        note("🔎 Live sync: JB link isn't set up, so items stay on the phone until the final send")
      }
      return
    }
    liveSyncTask = Task { [weak self] in
      await self?.runLiveBatch(list, plan: plan, reason: reason)
      self?.liveSyncTask = nil
    }
  }

  private func runLiveBatch(_ snapshot: PunchList, plan: LiveBatchPlan, reason: String) async {
    var list = snapshot
    var state = list.liveSync ?? LiveSyncState()
    let leaf = state.folder ?? list.uploadFolderName(now: Date())
    if state.folder == nil {
      state.folder = leaf
      list.liveSync = state
      mergeLiveSync(state, into: snapshot.id)       // pin the folder before the first upload
    }
    var bg = UIBackgroundTaskIdentifier.invalid
    bg = UIApplication.shared.beginBackgroundTask(withName: "punch-live-sync") { [weak self] in
      self?.note("🔎 Live sync: background time ran out mid-batch; retrying next cycle")
    }
    defer { if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) } }

    var pushedPhotos: [LiveBatchPlan.PhotoUpload] = []
    do {
      let path = try await jb.uploadLiveBatch(
        list, folderLeaf: leaf, plan: plan,
        photos: { id, name in self.store.photoData(listID: id, fileName: name) },
        onPhotoUploaded: { pushedPhotos.append($0) })
      state = LiveBatchPlanner.markingPhotos(pushedPhotos, in: state)
      if plan.needsWebhook {
        try await jb.sendPunchListItemsNotice(path: path, plan: plan, itemCount: snapshot.items.count, site: snapshot.site)
      }
      state = LiveBatchPlanner.markingSynced(snapshot, in: state)
      mergeLiveSync(state, into: snapshot.id)
      let n = plan.notifyItemIDs.count
      let photos = plan.photoUploads.count
      note("🔎 Live sync (\(reason)): \(n == 0 ? "list updated" : "\(n) item\(n == 1 ? "" : "s") sent to JB")\(photos > 0 ? ", \(photos) new photo\(photos == 1 ? "" : "s")" : "") — \(path)")
    } catch {
      state = LiveBatchPlanner.markingPhotos(pushedPhotos, in: state)
      mergeLiveSync(state, into: snapshot.id)
      note("🔎 Live sync failed (\(error.localizedDescription)) — will retry in \(Int(LiveSyncPolicy.interval)) s")
    }
  }

  /// Writes the live-sync state into the CURRENT copy of the list (items may have been added during the upload).
  private func mergeLiveSync(_ state: LiveSyncState, into listID: UUID) {
    guard var cur = (currentList?.id == listID ? currentList : lists.first { $0.id == listID }) else { return }
    cur.liveSync = state
    try? store.save(cur)
    if currentList?.id == listID { currentList = cur }
  }

  private func retryPendingUploads(speakResult: Bool) async {
    reloadLists()
    let due = lists.filter { $0.needsUpload }
    for list in due {
      await uploadListAndNotify(list, speakResult: speakResult)
    }
  }

  /// Polling delivers replies through `jb.onReplies` (queued and spoken at a safe moment).
  private func speakNewJBReplies() async {
    _ = await jb.pollOnce()
    await drainReplyQueue()
  }

  /// Short background / lock-screen clip → Grok STT, used to spot the wake phrase when Apple's
  /// recognizer only returns “Hey” (or nothing) while the phone is locked. Cost is $0.10/hour
  /// of audio, capped at 5 minutes per day (~$0.008).
  private func transcribeBackgroundWakeClip(_ data: Data, duration: Double) async -> String? {
    let key = KeychainStore.get(account: AIProvider.xai.keychainAccount)
    guard let key, !key.isEmpty else {
      note("🔎 Background wake-spot STT skipped — no xAI key saved")
      return nil
    }
    var budget = STTBudgetStore.load()
    let day = STTBudget.dayKey()
    budget = budget.rolled(to: day)
    if let why = BackgroundWakePolicy.skipReason(
      clipDuration: duration,
      usedToday: budget.wakeSpotSeconds,
      clipsInLastMinute: 0,
      lastSent: nil
    ), why.contains("cap") {
      note("🔎 Background wake-spot STT skipped — \(why)")
      return nil
    }
    let result = await GrokSTT.transcribe(
      wav: data,
      language: ListeningLanguage.languageCode(of: settings.localeID),
      apiKey: key,
      extraKeyterms: WakeVariants.contextualStrings(for: settings.wakePhrase, learnedNames: LearnedWakeAliasStore.names(for: settings.wakePhrase)))
    if let result {
      let billed = result.duration > 0 ? result.duration : duration
      budget = budget.recording(seconds: billed, on: day)
      STTBudgetStore.save(budget)
      note("🔎 Background Grok STT: \(GrokTranscription.costSummary(duration: billed)) (today \(Int(budget.wakeSpotSeconds)) s of \(Int(BackgroundWakePolicy.dailyCap)) s) — “\(result.text.prefix(80))”")
      return result.text
    }
    note("🔎 Background Grok STT failed or timed out")
    return nil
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
    listener.stop(reason: "phone call or other audio interruption")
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
      let frame = await glasses.endCapture()
      if FrameCheck.evaluate(frame: frame, questionEndedAt: .distantPast, stats: frame.flatMap { FramePixels.stats(of: $0.jpeg) }).isOK {
        jpeg = frame?.jpeg
      }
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
    } else if resumeListening && wantListening {
      await startListening(mode: .wakeWord)
    } else {
      state = .off
    }
  }

  // MARK: - Always-Listening + Push-to-Talk

  /// Always-Listening toggle. On: start wake-word listening. Off: stop listening and release the
  /// audio session so AirPods can play music at full (A2DP) quality.
  func setAlwaysListening(_ on: Bool) {
    UserDefaults.standard.set(on, forKey: Keys.alwaysListening)
    if on {
      if !state.isRunning { start() }
    } else if !pushToTalkActive {
      if state.isRunning || wantListening { stop() }
    }
  }

  private func handlePushToTalkSignal() {
    guard JarvisPushToTalkSignal.consume() else { return }
    startPushToTalk()
  }

  /// Captures ONE utterance without requiring the wake phrase.
  func startPushToTalk() {
    if punchListActive {
      note("Push-to-Talk ignored — a punch list is in progress")
      return
    }
    if pushToTalkActive { return }
    settings = AppSettings.load()
    sessionTask?.cancel()
    speaker.stop()
    if listener.phase != .stopped { listener.stop(reason: "Push-to-Talk") }
    pushToTalkActive = true
    questionWasPushToTalk = true
    resumeListening = settings.alwaysListening
    state = .heardWake
    beginKeepAlive("push-to-talk")
    note("🎙️ Push-to-Talk — listening for one question (no wake phrase needed)")
    sessionTask = Task {
      do {
        try await listener.start(config: .init(
          wakePhrase: settings.wakePhrase,
          startPhrases: [],
          localeID: settings.localeID,
          silenceTimeout: settings.silenceTimeout,
          requireOnDevice: settings.requireOnDevice,
          allowPhoneFallback: settings.allowPhoneMic,
          mode: .utterance,
          requireWakePhrase: false,
          learnedNames: LearnedWakeAliasStore.names(for: settings.wakePhrase)))
        let src = AudioRoute.currentSource()
        audioSourceLabel = src.label
        note("🎙️ Push-to-Talk mic: \(src.label) (\(src.rawValue)) — \(listener.routeSummary)")
        if settings.playEarcon {
          AudioRoute.prepareForPlayback(allowPhoneFallback: settings.allowPhoneMic)
          Earcon.playListening()
        }
      } catch {
        pushToTalkActive = false
        note("⚠️ Push-to-Talk couldn't start: \(error.localizedDescription)")
        await resumeAfterTurn()
        return
      }
      pushToTalkTimeout?.cancel()
      pushToTalkTimeout = Task { [weak self] in
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        guard let self, !Task.isCancelled, self.pushToTalkActive else { return }
        // Nothing said within 10 s: give up this Push-to-Talk.
        if self.listener.phase == .listening {
          self.listener.stop(reason: "Push-to-Talk timed out")
          self.pushToTalkActive = false
          self.note("Push-to-Talk: no speech heard within 10 s.")
          await self.resumeAfterTurn()
        }
      }
    }
  }

  /// Returns to wake listening if Always-Listening is on, otherwise goes idle and releases audio.
  private func resumeAfterTurn() async {
    pushToTalkActive = false
    questionWasPushToTalk = false
    if AppSettings.load().alwaysListening || (wantListening && resumeListening && !pushToTalkIdlePreferred()) {
      wantListening = true
      try? await Task.sleep(nanoseconds: 300_000_000)
      await startListening(mode: .wakeWord)
    } else {
      AudioRoute.deactivate()
      state = .off
    }
  }

  private func pushToTalkIdlePreferred() -> Bool { !AppSettings.load().alwaysListening }

  // MARK: - Jarvis Bridge

  /// Sends the captured question WAV to Jarvis on the Ally. Returns true when the exchange was
  /// handled (reply played, or deliberately silent). Returns false to fall back to the Grok loop.
  private func tryJarvisBridge(audio: (data: Data, duration: Double), pushToTalk: Bool) async -> Bool {
    state = .thinking
    let source = lastCaptureSource
    audioSourceLabel = source.label
    note(String(format: "🛰️ Jarvis Bridge: sending %.1f s of audio (%@, push-to-talk %@)…",
                audio.duration, source.rawValue, pushToTalk ? "true" : "false"))
    let (outcome, via) = await JarvisBridgeClient.shared.sendVoice(
      wav: audio.data, source: source, pushToTalk: pushToTalk,
      lanURL: settings.jarvisLanURL, tailscaleURL: settings.jarvisTailscaleURL,
      token: JarvisBridgeClient.savedToken)
    guard !Task.isCancelled, !audioInterrupted else { return true }
    let route = via?.rawValue ?? "—"
    switch outcome {
    case .speak(let reply):
      lastQuestion = reply.transcript.isEmpty ? lastQuestion : reply.transcript
      lastAnswer = reply.replyText
      let sim = reply.speakerSimilarity.map { String(format: "%.2f", $0) } ?? "n/a"
      note("🛰️ Jarvis (\(route)) heard: “\(reply.transcript.prefix(120))”")
      note("🛰️ Jarvis (\(route)) reply: “\(reply.replyText.prefix(160))” • speaker similarity \(sim)")
      state = .speaking
      var played = false
      if let wav = reply.audioWAV {
        AudioRoute.prepareForPlayback(allowPhoneFallback: settings.allowPhoneMic)
        played = await speaker.playWAV(wav)
      }
      if !played, !reply.replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        await speak(reply.replyText)
      } else if !played {
        state = .speaking
      }
      await resumeAfterSpokenTurn()
      return true
    case .ignoredSpeaker:
      note("🛰️ Jarvis (\(route)): speaker not recognized — ignored quietly")
      lastAnswer = ""
      await resumeAfterSpokenTurn()
      return true
    case .empty:
      note("🛰️ Jarvis (\(route)): empty utterance — back to listening")
      await resumeAfterSpokenTurn()
      return true
    case .fallback(let why):
      note("🛰️ Jarvis Bridge unavailable (\(why)) — using the built-in Grok voice loop")
      return false
    }
  }

  /// Same resume rules as speakAndResume, for turns that may not have spoken anything.
  private func resumeAfterSpokenTurn() async {
    guard !Task.isCancelled, !audioInterrupted else { return }
    if pushToTalkActive || questionWasPushToTalk {
      pushToTalkActive = false
      questionWasPushToTalk = false
      if !JarvisBridge.resumeWakeAfterPushToTalk(alwaysListening: AppSettings.load().alwaysListening) {
        glasses.stopCamera()
        AudioRoute.deactivate()
        state = .off
        return
      }
      wantListening = true
      resumeListening = true
    }
    if !resumeListening && !wantListening {
      AudioRoute.deactivate()
      state = .off
      return
    }
    try? await Task.sleep(nanoseconds: 400_000_000)
    await startListening(mode: punchListActive ? .utterance : .wakeWord)
  }
}
