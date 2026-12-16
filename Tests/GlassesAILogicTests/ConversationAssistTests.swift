import XCTest
@testable import GlassesAILogic

final class ConversationAssistTests: XCTestCase {
  private let suite = "ConversationAssistTests"

  override func tearDown() {
    UserDefaults().removePersistentDomain(forName: suite)
    super.tearDown()
  }

  private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

  // MARK: Question detection

  func testEnglishQuestions() {
    let yes = [
      "What time is the meeting?",
      "How does the valve work",
      "Can you check station 12?",
      "Where did you put the controller",
      "Jorge, what time is the meeting",
      "Tell me the pressure",
      "Why is the pump off",
    ]
    for line in yes {
      let hit = QuestionHeuristic.evaluate(line)
      XCTAssertTrue(hit.isQuestion, line)
      XCTAssertEqual(hit.language, "en", line)
    }
  }

  func testEnglishStatementsAreNotQuestions() {
    let no = [
      "The pump is running fine",
      "Yeah sounds good",
      "I know what you mean",
      "Thanks, perfect",
      "ok?",
      "Yes.",
    ]
    for line in no {
      XCTAssertFalse(QuestionHeuristic.evaluate(line).isQuestion, line)
    }
  }

  func testSpanishQuestions() {
    let yes = [
      "¿Qué hora es?",
      "Cómo está el riego hoy",
      "Cuándo llega el pedido",
      "Dónde está la válvula",
      "Por qué bajó la presión",
      "Cuánto falta de agua",
      "¿Me puedes decir la estación?",
      "Oye Jorge, cuál es el controlador",
    ]
    for line in yes {
      let hit = QuestionHeuristic.evaluate(line)
      XCTAssertTrue(hit.isQuestion, line)
      XCTAssertEqual(hit.language, "es", line)
    }
  }

  func testSpanishStatementsAreNotQuestions() {
    XCTAssertFalse(QuestionHeuristic.evaluate("El controlador está bien").isQuestion)
    XCTAssertFalse(QuestionHeuristic.evaluate("Gracias, perfecto").isQuestion)
    XCTAssertFalse(QuestionHeuristic.evaluate("La válvula quedó cerrada").isQuestion)
  }

  func testQuestionMarkIntonationAndAcknowledgement() {
    XCTAssertTrue(QuestionHeuristic.evaluate("the valve is closed, right?").isQuestion)
    XCTAssertFalse(QuestionHeuristic.evaluate("yeah?").isQuestion)
    XCTAssertTrue(QuestionHeuristic.evaluate("¿listo para caminar el sitio?").isQuestion)
  }

  // MARK: Owner speech and routing

  func testEchoOfLastAnswerIsOwner() {
    let answer = "It's at three o'clock today"
    let guess = OwnerSpeech.classify(text: "It's at three o'clock today", pitchHz: nil, profile: nil, lastSpokenAnswer: answer)
    XCTAssertEqual(guess, .owner)
    let route = ConversationAssistRouter.route(
      text: answer, recognizerLocale: "en-US", confidence: 0.9,
      pitchHz: nil, profile: nil, lastSpokenAnswer: answer)
    XCTAssertEqual(route, .contextOnly(speaker: "owner"))
  }

  func testPitchProfileSeparatesOwnerFromOther() {
    let profile = VoiceProfile(meanPitchHz: 140, pitchSpreadHz: 4, sampleCount: 6)
    XCTAssertTrue(OwnerSpeech.pitchMatches(hz: 148, profile: profile))
    XCTAssertFalse(OwnerSpeech.pitchMatches(hz: 220, profile: profile))
    XCTAssertEqual(
      OwnerSpeech.classify(text: "Where is the valve", pitchHz: 142, profile: profile, lastSpokenAnswer: ""),
      .owner)
    XCTAssertEqual(
      OwnerSpeech.classify(text: "Where is the valve", pitchHz: 230, profile: profile, lastSpokenAnswer: ""),
      .other)
    let other = ConversationAssistRouter.route(
      text: "Where is the valve", recognizerLocale: "en-US", confidence: 0.8,
      pitchHz: 230, profile: profile, lastSpokenAnswer: "")
    XCTAssertEqual(other, .confirm(speaker: "other", refineWithSTT: false))
    let mine = ConversationAssistRouter.route(
      text: "Where is the valve", recognizerLocale: "en-US", confidence: 0.8,
      pitchHz: 142, profile: profile, lastSpokenAnswer: "")
    XCTAssertEqual(mine, .contextOnly(speaker: "owner"))
  }

  func testNameAddressWithoutProfileIsSomeoneElse() {
    XCTAssertEqual(
      OwnerSpeech.classify(text: "Jorge, what time is it", pitchHz: nil, profile: nil, lastSpokenAnswer: ""),
      .other)
  }

  func testRepeatCommandsDoNotCallGrok() {
    XCTAssertTrue(RepeatCommand.isRepeat("repeat"))
    XCTAssertTrue(RepeatCommand.isRepeat("say that again"))
    XCTAssertTrue(RepeatCommand.isRepeat("repite eso"))
    XCTAssertTrue(RepeatCommand.isRepeat("qué dijiste"))
    XCTAssertTrue(RepeatCommand.isRepeat("please repeat that"))
    XCTAssertFalse(RepeatCommand.isRepeat("can you repeat the work order number"))
    let route = ConversationAssistRouter.route(
      text: "repite", recognizerLocale: "es-MX", confidence: 0.5,
      pitchHz: 140, profile: VoiceProfile(meanPitchHz: 140, pitchSpreadHz: 2, sampleCount: 4),
      lastSpokenAnswer: "A las tres")
    XCTAssertEqual(route, .repeatLast)
  }

  func testStatementIsContextOnly() {
    let route = ConversationAssistRouter.route(
      text: "The pump is running fine", recognizerLocale: "en-US", confidence: 0.9,
      pitchHz: nil, profile: nil, lastSpokenAnswer: "")
    XCTAssertEqual(route, .contextOnly(speaker: "unknown"))
  }

  func testSpanishQuestionOnEnglishRecognizerAsksForSTT() {
    let route = ConversationAssistRouter.route(
      text: "¿Dónde está la válvula?", recognizerLocale: "en-US", confidence: 0.8,
      pitchHz: nil, profile: nil, lastSpokenAnswer: "")
    XCTAssertEqual(route, .confirm(speaker: "unknown", refineWithSTT: true))
    let named = ConversationAssistRouter.route(
      text: "Jorge, ¿dónde está la válvula?", recognizerLocale: "en-US", confidence: 0.8,
      pitchHz: nil, profile: nil, lastSpokenAnswer: "")
    XCTAssertEqual(named, .confirm(speaker: "other", refineWithSTT: true))
  }

  func testLowConfidenceRefinesTranscript() {
    XCTAssertTrue(TranscriptRoute.shouldRefine(text: "What time is it", recognizerLocale: "en-US", confidence: 0.1))
    XCTAssertFalse(TranscriptRoute.shouldRefine(text: "What time is it", recognizerLocale: "en-US", confidence: 0.8))
    XCTAssertNil(TranscriptRoute.sttLanguage(text: "¿Dónde está?", recognizerLocale: "en-US"))
    XCTAssertEqual(TranscriptRoute.sttLanguage(text: "What time is it", recognizerLocale: "en-US"), "en")
  }

  // MARK: Context trimming

  func testRollingTranscriptDropsLinesOlderThanTwoMinutes() {
    var transcript = RollingTranscript()
    let now = Date(timeIntervalSince1970: 10_000)
    transcript.add(speaker: "other", text: "old question", now: now.addingTimeInterval(-121))
    transcript.add(speaker: "other", text: "still here", now: now.addingTimeInterval(-30))
    transcript.trim(now: now)
    XCTAssertEqual(transcript.lines.map(\.text), ["still here"])
  }

  func testRollingTranscriptKeepsTheNewestCharacters() {
    var transcript = RollingTranscript(maxAge: 120, maxCharacters: 1_600)
    let now = Date()
    let chunk = String(repeating: "a", count: 500)
    for i in 0..<5 {
      transcript.add(speaker: "other", text: "\(i) \(chunk)", now: now.addingTimeInterval(Double(i)))
    }
    XCTAssertLessThanOrEqual(transcript.characterCount, 1_600)
    XCTAssertEqual(transcript.lines.count, 3)
    XCTAssertTrue(transcript.lines.first?.text.hasPrefix("2 ") == true)
    XCTAssertTrue(transcript.lines.last?.text.hasPrefix("4 ") == true)
  }

  func testRollingTranscriptClears() {
    var transcript = RollingTranscript()
    transcript.add(speaker: "other", text: "hello there", now: Date())
    transcript.clear()
    XCTAssertTrue(transcript.lines.isEmpty)
    XCTAssertEqual(transcript.render(), "")
  }

  func testExchangeTail() {
    let pairs = (0..<6).map { SpokenExchange(question: "q\($0)", answer: "a\($0)") }
    let tail = AssistLists.tail(pairs, max: 5)
    XCTAssertEqual(tail.map(\.question), ["q1", "q2", "q3", "q4", "q5"])
    XCTAssertTrue(AssistLists.render(pairs, limit: 1).hasPrefix("Q: q5"))
  }

  // MARK: Settings

  func testSettingsDefaultsAndClamps() {
    let loaded = ConversationAssistSettings.load(defaults)
    XCTAssertEqual(loaded.volume, ConversationAssistSettings.defaultVolume, accuracy: 0.001)
    XCTAssertTrue(loaded.playChime)
    XCTAssertFalse(loaded.consentAccepted)
    XCTAssertEqual(loaded.workContext, "")
    XCTAssertNil(loaded.voiceProfile)
    XCTAssertEqual(ConversationAssistSettings.clampedVolume(0), ConversationAssistSettings.minVolume)
    XCTAssertEqual(ConversationAssistSettings.clampedVolume(4), ConversationAssistSettings.maxVolume)
    XCTAssertEqual(ConversationAssistSettings.clampedVolume(.nan), ConversationAssistSettings.defaultVolume)
  }

  func testSettingsRoundTrip() {
    let profile = VoiceProfile(meanPitchHz: 132.5, pitchSpreadHz: 6, sampleCount: 8)
    let settings = ConversationAssistSettings(
      workContext: "Irrigation and water management. Controllers, stations, and site walks.",
      volume: 0.9,
      playChime: false,
      consentAccepted: true,
      voiceProfile: profile)
    XCTAssertEqual(settings.volume, ConversationAssistSettings.maxVolume, accuracy: 0.001)
    settings.save(defaults)
    let again = ConversationAssistSettings.load(defaults)
    XCTAssertEqual(again.workContext, settings.workContext)
    XCTAssertEqual(again.volume, ConversationAssistSettings.maxVolume, accuracy: 0.001)
    XCTAssertFalse(again.playChime)
    XCTAssertTrue(again.consentAccepted)
    XCTAssertEqual(again.voiceProfile, profile)
    ConversationAssistSettings.clearVoiceProfile(defaults)
    XCTAssertNil(ConversationAssistSettings.load(defaults).voiceProfile)
    XCTAssertTrue(ConversationAssistSettings.load(defaults).consentAccepted)
  }

  // MARK: Prompts, answers, locale, silence, model

  func testConfirmationParser() {
    XCTAssertEqual(ConversationAssistPrompt.parseConfirmation("YES en"), .directed(language: "en"))
    XCTAssertEqual(ConversationAssistPrompt.parseConfirmation("YES es"), .directed(language: "es"))
    XCTAssertEqual(ConversationAssistPrompt.parseConfirmation("NO"), .ignore)
    XCTAssertEqual(ConversationAssistPrompt.parseConfirmation("No, Jorge is talking."), .ignore)
    XCTAssertEqual(ConversationAssistPrompt.parseConfirmation("Yes, Spanish."), .directed(language: "es"))
    XCTAssertEqual(ConversationAssistPrompt.parseConfirmation("YES", fallbackLanguage: "es"), .directed(language: "es"))
    XCTAssertEqual(ConversationAssistPrompt.parseConfirmation(""), .ignore)
    XCTAssertEqual(ConversationAssistPrompt.parseConfirmation("maybe later"), .ignore)
  }

  func testPromptsStayOffTheWakeWordAndUseWorkContext() {
    XCTAssertFalse(ConversationAssistPrompt.confirmationSystem.lowercased().contains("jarvis"))
    XCTAssertFalse(ConversationAssistPrompt.confirmationSystem.lowercased().contains("wake"))
    let user = ConversationAssistPrompt.confirmationUser(
      utterance: "¿Cuánto falta?", context: "[other] hola", workContext: "irrigation")
    XCTAssertTrue(user.contains("irrigation"))
    XCTAssertTrue(user.contains("¿Cuánto falta?"))
    let es = ConversationAssistPrompt.answerSystem(workContext: "riego", language: "es", allowSearch: false)
    XCTAssertTrue(es.contains("Spanish"))
    XCTAssertTrue(es.contains("riego"))
    let en = ConversationAssistPrompt.answerSystem(workContext: "", language: "en", allowSearch: true)
    XCTAssertTrue(en.contains("English"))
    XCTAssertTrue(en.contains("Search only"))
  }

  func testAnswerIsCappedAtTwoSentences() {
    XCTAssertEqual(
      ConversationAssistPrompt.limitSentences("One. Two. Three."),
      "One. Two.")
    XCTAssertEqual(ConversationAssistPrompt.limitSentences("Just one thought"), "Just one thought")
    XCTAssertEqual(
      ConversationAssistPrompt.limitSentences("The pressure is 3.5 bar. Stop the pump. Call me."),
      "The pressure is 3.5 bar. Stop the pump.")
    XCTAssertEqual(ConversationAssistPrompt.limitSentences("**Hello.** There.\nMore."), "Hello. There.")
  }

  func testLocaleFollowsTheUtterance() {
    XCTAssertEqual(ConversationLocale.next(current: "en-US", text: "What time is it"), "en-US")
    XCTAssertEqual(ConversationLocale.next(current: "en-US", text: "¿Cuánto falta de agua?"), "es-MX")
    XCTAssertEqual(ConversationLocale.next(current: "es-MX", text: "Where is the valve"), "en-US")
    XCTAssertEqual(ConversationLocale.next(current: "es-MX", text: "mmm"), "es-MX")
  }

  func testSilenceGatePausesAndResumes() {
    var gate = SilenceGate.listening
    gate = gate.advanced(rms: 0.001, dt: 7.9)
    XCTAssertFalse(gate.paused)
    gate = gate.advanced(rms: 0.001, dt: 0.2)
    XCTAssertTrue(gate.paused)
    gate = gate.advanced(rms: 0.05, dt: 0.1)
    XCTAssertTrue(gate.paused)
    gate = gate.advanced(rms: 0.05, dt: 0.2)
    XCTAssertFalse(gate.paused)
  }

  func testFreshFactsAndModelChoice() {
    XCTAssertTrue(FreshFacts.needed("what's the weather right now"))
    XCTAssertTrue(FreshFacts.needed("¿Cuánto cuesta el metro de tubería?"))
    XCTAssertFalse(FreshFacts.needed("which station is leaking"))
    XCTAssertEqual(ConversationAssistModel.model(configured: "grok-4.7"), ConversationAssistModel.fastSKU)
    XCTAssertEqual(ConversationAssistModel.model(configured: "grok-4-fast"), "grok-4-fast")
    XCTAssertEqual(ConversationAssistModel.model(configured: "grok-mini"), "grok-mini")
    XCTAssertEqual(ConversationAssistModel.reasoning(configured: "high"), "low")
    XCTAssertEqual(ConversationAssistModel.reasoning(configured: "none"), "none")
  }

  func testPitchOfASineAndProfile() {
    let rate = 16_000.0
    let samples = (0..<16_000).map { i in Float(sin(2 * Double.pi * 140 * Double(i) / rate) * 0.4) }
    let hz = PitchEstimate.fundamentalHz(samples: samples, sampleRate: rate)
    XCTAssertNotNil(hz)
    XCTAssertEqual(hz ?? 0, 140, accuracy: 8)
    let quiet = [Float](repeating: 0, count: 4_000)
    XCTAssertNil(PitchEstimate.fundamentalHz(samples: quiet, sampleRate: rate))
    let readings = PitchEstimate.readings(samples: samples, sampleRate: rate, windowSeconds: 0.45)
    let profile = PitchEstimate.profile(from: readings)
    XCTAssertNotNil(profile)
    XCTAssertGreaterThanOrEqual(profile?.sampleCount ?? 0, 2)
    XCTAssertEqual(profile?.meanPitchHz ?? 0, 140, accuracy: 8)
  }

  func testConsentNoticeMentionsCaliforniaAndNoStoredAudio() {
    let body = ConversationAssistNotice.body
    XCTAssertTrue(body.contains("California"))
    XCTAssertTrue(body.contains("never saved"))
    XCTAssertTrue(body.lowercased().contains("wake word"))
    XCTAssertTrue(body.contains("two minutes"))
  }

  func testTimingBudgetLeavesRoomForAShortWhisper() {
    XCTAssertLessThan(ConversationAssistTiming.utteranceSilence, 1.2)
    XCTAssertGreaterThanOrEqual(ConversationAssistTiming.silencePauseAfter, 6)
    let budget = ConversationAssistTiming.confirmTimeout + ConversationAssistTiming.answerTimeout
    XCTAssertLessThan(budget, 4.2)
    XCTAssertGreaterThan(ConversationAssistTiming.confirmTimeout, 0.5)
  }
}
