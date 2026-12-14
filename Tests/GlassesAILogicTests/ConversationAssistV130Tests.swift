import XCTest
@testable import GlassesAILogic

final class ConversationAssistV130Tests: XCTestCase {
  private let suite = "ConversationAssistV130"

  override func tearDown() {
    UserDefaults().removePersistentDomain(forName: suite)
    super.tearDown()
  }

  private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

  func testQuestionEndsOnAShorterPause() {
    XCTAssertEqual(Endpointing.silence(for: "What time is it?"), Endpointing.questionPause)
    XCTAssertEqual(Endpointing.silence(for: "¿Dónde está la válvula?"), Endpointing.questionPause)
    XCTAssertEqual(Endpointing.silence(for: "The pump is running fine"), ConversationAssistTiming.utteranceSilence)
    XCTAssertLessThan(Endpointing.questionPause, ConversationAssistTiming.utteranceSilence)
  }

  func testRecognizerRestartsBeforeTheOneMinuteLimit() {
    XCTAssertFalse(RecognizerHealth.shouldRestart(taskAge: 10, idle: 2))
    XCTAssertTrue(RecognizerHealth.shouldRestart(taskAge: 50, idle: 0.5))
    XCTAssertFalse(RecognizerHealth.shouldRestart(taskAge: 50, idle: 0.1))
  }

  func testSmallTalkCanBeIgnoredOrBrief() {
    XCTAssertTrue(QuestionHeuristic.evaluate("How are you?").isQuestion)
    XCTAssertTrue(SmallTalk.isSmallTalk("How are you?"))
    XCTAssertTrue(SmallTalk.isSmallTalk("¿Qué tal?"))
    XCTAssertFalse(SmallTalk.isSmallTalk("How does the valve work"))
    let ignored = ConversationAssistRouter.route(
      text: "How are you?", recognizerLocale: "en-US", confidence: 0.9,
      pitchHz: nil, profile: nil, lastSpokenAnswer: "", smallTalk: .ignore)
    XCTAssertEqual(ignored, .contextOnly(speaker: "unknown"))
    let brief = ConversationAssistRouter.route(
      text: "¿Qué tal?", recognizerLocale: "es-MX", confidence: 0.9,
      pitchHz: nil, profile: nil, lastSpokenAnswer: "", smallTalk: .brief)
    XCTAssertEqual(brief, .briefReply(speaker: "unknown", language: "es", line: "Bien, gracias."))
  }

  func testFollowUpUsesContextAndSpeakingIsDropped() {
    XCTAssertFalse(FollowUp.isFollowUp("and the other one", hasContext: false))
    XCTAssertTrue(FollowUp.isFollowUp("and the other one", hasContext: true))
    XCTAssertTrue(FollowUp.isFollowUp("y el otro", hasContext: true))
    XCTAssertFalse(QuestionHeuristic.evaluate("and the other one").isQuestion)
    let routed = ConversationAssistRouter.route(
      text: "and the other one", recognizerLocale: "en-US", confidence: 0.8,
      pitchHz: nil, profile: nil, lastSpokenAnswer: "", hasContext: true)
    XCTAssertEqual(routed, .confirm(speaker: "unknown", refineWithSTT: false))
    let quiet = ConversationAssistRouter.route(
      text: "Where is the valve", recognizerLocale: "en-US", confidence: 0.8,
      pitchHz: nil, profile: nil, lastSpokenAnswer: "", speaking: true)
    XCTAssertEqual(quiet, .drop)
  }

  func testReplyLanguageChoice() {
    XCTAssertEqual(ReplyLanguageChoice.resolved(preference: .asker, asker: "es"), "es")
    XCTAssertEqual(ReplyLanguageChoice.resolved(preference: .english, asker: "es"), "en")
    XCTAssertEqual(ReplyLanguageChoice.resolved(preference: .asker, asker: "en"), "en")
  }

  func testStreamEmitsTheFirstSentenceBeforeTheRest() {
    var stream = SentenceStream()
    XCTAssertEqual(stream.append("The pressure is 3.5 bar. "), ["The pressure is 3.5 bar."])
    XCTAssertEqual(stream.append("Stop the pump. Call me."), ["Stop the pump."])
    XCTAssertNil(stream.finish())
    var short = SentenceStream()
    XCTAssertTrue(short.append("Just one thought").isEmpty)
    XCTAssertEqual(short.finish(), "Just one thought")
  }

  func testChatStreamDelta() {
    let line = #"data: {"choices":[{"delta":{"content":"Hello"}}]}"#
    XCTAssertEqual(ChatStream.delta(from: line), "Hello")
    XCTAssertNil(ChatStream.delta(from: "data: [DONE]"))
    XCTAssertTrue(ChatStream.isDone("data: [DONE]"))
    XCTAssertNil(ChatStream.delta(from: ""))
  }

  func testHistoryIsTextOnlyAndCapped() throws {
    let entry = AssistHistoryEntry(question: "Where is the valve?", answer: "By the pump.", language: "en", at: Date(timeIntervalSince1970: 10))
    var items: [AssistHistoryEntry] = []
    for i in 0..<45 {
      items = AssistHistory.appended(items, AssistHistoryEntry(question: "q\(i)", answer: "a\(i)", language: "en", at: Date()))
    }
    XCTAssertEqual(items.count, AssistHistory.maxEntries)
    XCTAssertEqual(items.first?.question, "q5")
    let data = try AssistHistory.json([entry])
    XCTAssertFalse(AssistHistory.looksLikeAudio(data))
    let loaded = try AssistHistory.load(from: data)
    XCTAssertEqual(loaded.first?.answer, "By the pump.")
    AssistHistory.saveStored([entry], defaults)
    XCTAssertEqual(AssistHistory.loadStored(defaults).first?.question, "Where is the valve?")
  }

  func testTimingLogKeepsTheNewest() {
    var log: [AssistTiming] = []
    for i in 0..<15 {
      log = AssistTimings.appended(log, AssistTiming(question: "q\(i)", detectMs: i, answerMs: i, speakMs: i, path: "stream"))
    }
    XCTAssertEqual(log.count, AssistTimings.maxEntries)
    XCTAssertEqual(log.first?.question, "q3")
    XCTAssertEqual(log.last?.path, "stream")
  }

  func testEnrollmentConfidenceAndLegacyProfile() throws {
    let steady = EnrollmentScore.confidence(meanHz: 140, spreadHz: 2, sampleCount: 10)
    let shaky = EnrollmentScore.confidence(meanHz: 140, spreadHz: 40, sampleCount: 2)
    XCTAssertGreaterThan(steady, 0.8)
    XCTAssertLessThan(shaky, steady)
    XCTAssertEqual(EnrollmentCue.prompt(elapsed: 1).contains("Jorge"), true)
    XCTAssertEqual(EnrollmentCue.minVoiced, 5)
    XCTAssertEqual(EnrollmentCue.maxElapsed, 20)
    let legacy = #"{"meanPitchHz":120,"pitchSpreadHz":4,"sampleCount":6}"#.data(using: .utf8)!
    let profile = try JSONDecoder().decode(VoiceProfile.self, from: legacy)
    XCTAssertEqual(profile.meanPitchHz, 120)
    XCTAssertGreaterThan(profile.confidence, 0)
  }

  func testRouteBannerAndInterruptions() {
    XCTAssertNotNil(RouteBanner.text(glassesInputActive: false, glassesConnected: true, allowPhoneFallback: false))
    XCTAssertNil(RouteBanner.text(glassesInputActive: true, glassesConnected: true, allowPhoneFallback: false))
    XCTAssertNotNil(RouteBanner.text(glassesInputActive: false, glassesConnected: false, allowPhoneFallback: false))
    XCTAssertNil(RouteBanner.text(glassesInputActive: false, glassesConnected: false, allowPhoneFallback: true))
    XCTAssertEqual(AudioRecovery.action(for: .interruptionBegan), .hold)
    XCTAssertEqual(AudioRecovery.action(for: .interruptionEnded(shouldResume: true)), .resume)
    XCTAssertEqual(AudioRecovery.action(for: .interruptionEnded(shouldResume: false)), .hold)
    XCTAssertEqual(AudioRecovery.action(for: .routeChanged), .reassert)
    XCTAssertEqual(AudioRecovery.action(for: .mediaReset), .reassert)
  }

  func testNewSettingsRoundTrip() {
    let settings = ConversationAssistSettings(
      smallTalk: .brief, replyLanguage: .english, saveHistory: true)
    settings.save(defaults)
    let again = ConversationAssistSettings.load(defaults)
    XCTAssertEqual(again.smallTalk, .brief)
    XCTAssertEqual(again.replyLanguage, .english)
    XCTAssertTrue(again.saveHistory)
    XCTAssertFalse(ConversationAssistSettings.load(UserDefaults(suiteName: suite + ".empty")!).saveHistory)
  }
}