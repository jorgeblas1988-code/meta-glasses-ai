import XCTest
@testable import GlassesAILogic

final class FrameCheckTests: XCTestCase {
  private func jpeg(_ size: Int) -> Data {
    var d = Data([0xFF, 0xD8, 0xFF, 0xE0])
    d.append(Data(repeating: 0x11, count: max(0, size - 6)))
    d.append(contentsOf: [0xFF, 0xD9])
    return d
  }
  private let ended = Date(timeIntervalSince1970: 1_000_000)

  private func frame(_ size: Int = 40_000, at offset: TimeInterval) -> CapturedFrame {
    CapturedFrame(jpeg: jpeg(size), capturedAt: ended.addingTimeInterval(offset), width: 504, height: 896)
  }

  func testFreshGoodFrameIsOK() {
    let v = FrameCheck.evaluate(frame: frame(at: 1.2), questionEndedAt: ended, now: ended.addingTimeInterval(1.6),
                                stats: PixelStats(mean: 90, stdDev: 40))
    XCTAssertEqual(v, .ok)
  }
  func testNoFrame() {
    XCTAssertEqual(FrameCheck.evaluate(frame: nil, questionEndedAt: ended), .noFrame)
  }
  func testFrameBeforeQuestionEndedIsStale() {
    let v = FrameCheck.evaluate(frame: frame(at: -3), questionEndedAt: ended, now: ended.addingTimeInterval(1))
    if case .stale = v {} else { XCTFail("\(v)") }
  }
  func testOldFrameIsStale() {
    let v = FrameCheck.evaluate(frame: frame(at: 0.5), questionEndedAt: ended, now: ended.addingTimeInterval(30))
    if case .stale = v {} else { XCTFail("\(v)") }
  }
  func testNotJPEGAndTinyFramesRejected() {
    let bad = CapturedFrame(jpeg: Data(repeating: 0, count: 50_000), capturedAt: ended.addingTimeInterval(1))
    XCTAssertEqual(FrameCheck.evaluate(frame: bad, questionEndedAt: ended, now: ended.addingTimeInterval(1.5)), .notJPEG)
    let tiny = frame(1_000, at: 1)
    XCTAssertEqual(FrameCheck.evaluate(frame: tiny, questionEndedAt: ended, now: ended.addingTimeInterval(1.5)), .tooSmall(bytes: tiny.jpeg.count))
  }
  func testBlackAndFlatFramesRejected() {
    let now = ended.addingTimeInterval(1.5)
    if case .blank = FrameCheck.evaluate(frame: frame(at: 1), questionEndedAt: ended, now: now, stats: PixelStats(mean: 1, stdDev: 0.4)) {} else { XCTFail("flat black") }
    if case .blank = FrameCheck.evaluate(frame: frame(at: 1), questionEndedAt: ended, now: now, stats: PixelStats(mean: 250, stdDev: 0.4)) {} else { XCTFail("flat white") }
    XCTAssertEqual(FrameCheck.evaluate(frame: frame(at: 1), questionEndedAt: ended, now: now, stats: PixelStats(mean: 3, stdDev: 5)), .ok, "a dark but textured frame is a real photo")
    XCTAssertEqual(FrameCheck.evaluate(frame: frame(at: 1), questionEndedAt: ended, now: now, stats: PixelStats(mean: 25, stdDev: 12)), .ok, "a dim room is still a real photo")
  }
  func testJPEGMagic() {
    XCTAssertTrue(FrameCheck.looksLikeJPEG(jpeg(5000)))
    XCTAssertFalse(FrameCheck.looksLikeJPEG(Data()))
    XCTAssertFalse(FrameCheck.looksLikeJPEG(Data([0x89, 0x50, 0x4E, 0x47, 0x0D])))
  }
  func testNoPictureLineEnglishAndSpanish() {
    XCTAssertEqual(ImageGuard.noPictureLine(language: "en"), "I couldn't get a picture from the glasses, try again.")
    XCTAssertEqual(ImageGuard.noPictureLine(language: nil), "I couldn't get a picture from the glasses, try again.")
    XCTAssertTrue(ImageGuard.noPictureLine(language: "es").hasPrefix("No pude obtener una imagen"))
    XCTAssertTrue(ImageGuard.noPictureLine(language: "es-MX").hasPrefix("No pude"))
  }
  func testImageGuardPrompts() {
    let none = ImageGuard.adding(to: "Be brief.", hasImage: false)
    XCTAssertTrue(none.contains("No image is attached"))
    XCTAssertTrue(none.contains("Never describe a scene"))
    let with = ImageGuard.adding(to: "Be brief.", hasImage: true)
    XCTAssertTrue(with.contains("fresh photo"))
    XCTAssertFalse(with.contains("No image is attached"))
  }
  func testPhotoAnswersAreNotReplayedInHistory() {
    var h = ConversationHistory(maxTurns: 8)
    h.add(question: "what do you see", answer: "someone at a wooden table with rice and meat", hadPhoto: true)
    h.add(question: "what's 2 plus 2", answer: "Four.")
    let turns = h.recent()
    XCTAssertFalse(turns.contains { $0.text.contains("wooden table") })
    XCTAssertEqual(turns[1].text, ConversationHistory.photoAnswerPlaceholder)
    XCTAssertEqual(turns[3].text, "Four.")
  }
  func testVisualCue() {
    XCTAssertTrue(PhotoCue.needsPhoto("hey JB what do you see"))
    XCTAssertTrue(PhotoCue.needsPhoto("qué ves"))
  }
}

final class WorkRouterTests: XCTestCase {
  private func route(_ q: String, on: Bool = true) -> RouteDecision { WorkRouter.decide(q, workRoutingEnabled: on) }
  private func isJB(_ q: String, file: StaticString = #filePath, line: UInt = #line) {
    if case .jb(let explicit, _) = route(q) { XCTAssertFalse(explicit, q, file: file, line: line) } else { XCTFail("\(q) -> \(route(q))", file: file, line: line) }
  }
  private func isGrok(_ q: String, file: StaticString = #filePath, line: UInt = #line) {
    if case .grok = route(q) {} else { XCTFail("\(q) -> \(route(q))", file: file, line: line) }
  }

  func testWorkQuestionsGoToJB_English() {
    isJB("what's on my calendar tomorrow")
    isJB("what is my schedule today")
    isJB("any new emails")
    isJB("did I get any messages from Nissho")
    isJB("how much water did the Murrieta property use last month")   // weak: property+water? -> needs strong or 2 weak
    isJB("what's the water usage at Costco")
    isJB("which controllers are down at our sites")
    isJB("show me the meter readings for station 4")
    isJB("what work orders are open")
    isJB("read me my punch lists")
    isJB("remind me to call the crew at 3")
    isJB("what did I tell you about the Temecula job")
    isJB("do you remember the controller number at the school")
  }

  func testWorkQuestionsGoToJB_Spanish() {
    isJB("qué tengo en mi calendario mañana")
    isJB("cuál es mi agenda de hoy")
    isJB("tengo mensajes nuevos en mis correos")
    isJB("cuánto fue el consumo de agua en la propiedad")
    isJB("cuáles son las órdenes de trabajo abiertas")
    isJB("recuérdame llamar a Nissho")
    isJB("qué controladores tengo en mis propiedades")
  }

  func testGeneralAndChatStayWithGrok() {
    isGrok("what's the capital of France")
    isGrok("how tall is Mount Everest")
    isGrok("what time is it in Tokyo")
    isGrok("tell me a joke")
    isGrok("who won the Lakers game last night")
    isGrok("what's the weather like in Murrieta")
    isGrok("what's the weather at my property")           // weather → Grok with search
    isGrok("cuál es la capital de España")
    isGrok("cuéntame un chiste")
  }

  func testNotWorkLookalikes() {
    isGrok("where is the nearest gas station")
    isGrok("my xbox controller is not charging")
    isGrok("how do I pair a game controller")
    isGrok("dónde hay una estación de gasolina")
  }

  func testVisualQuestionsStayWithGrok() {
    isGrok("what do you see")
    isGrok("what is this")
    isGrok("what station is this")
    isGrok("read this label")
    isGrok("qué es esto")
    isGrok("mira esto qué controlador es")
  }

  func testWorkTopicBeatsWeakPhotoCue() {
    // "how many" is a photo cue, but there's nothing to look at here.
    isJB("how many stations are at the Nissho site")
  }

  func testExplicitTellJBAlwaysRoutes() {
    for q in ["tell JB the pump is down", "ask JB what's on my calendar", "ask JB what the capital of France is",
              "Pregúntale a JB cuánto es dos más dos", "dile a JB que llegué"] {
      XCTAssertEqual(route(q), .jb(explicit: true, reason: "you said “tell/ask JB”"), q)
    }
    // …even when the work-routing toggle is off
    XCTAssertEqual(route("tell JB hello", on: false), .jb(explicit: true, reason: "you said “tell/ask JB”"))
  }

  func testAskGrokForcesGrok() {
    XCTAssertEqual(route("ask Grok what's on my calendar"), .grok(question: "what's on my calendar"))
    XCTAssertEqual(route("Ask Grok, what is my schedule"), .grok(question: "what is my schedule"))
    XCTAssertEqual(route("pregúntale a Grok qué hay en mi calendario"), .grok(question: "qué hay en mi calendario"))
    XCTAssertEqual(route("hey JB ask grok how many controllers are there"), .grok(question: "how many controllers are there"))
  }

  func testToggleOffKeepsEverythingWithGrokExceptExplicit() {
    XCTAssertEqual(route("what's on my calendar", on: false), .grok(question: "what's on my calendar"))
    XCTAssertEqual(route("remind me to call Bob", on: false), .grok(question: "remind me to call Bob"))
  }

  func testUnsureCases() {
    XCTAssertEqual(route("how many feet are in a meter"), .unsure)
    XCTAssertEqual(route("what's my favorite kind of pizza again"), .unsure)
  }

  func testClassifierParsing() {
    XCTAssertEqual(WorkRouter.parseClassifier("{\"jb\":true}"), true)
    XCTAssertEqual(WorkRouter.parseClassifier("{\"jb\": false}"), false)
    XCTAssertEqual(WorkRouter.parseClassifier("```json\n{\"jb\":true}\n```"), true)
    XCTAssertEqual(WorkRouter.parseClassifier("Sure! {\"jb\":\"yes\"} done"), true)
    XCTAssertNil(WorkRouter.parseClassifier("maybe"))
    XCTAssertNil(WorkRouter.parseClassifier("{\"other\":1}"))
  }

  func testAckLineLanguage() {
    XCTAssertEqual(WorkRouter.askingJBLine(language: "en"), "Asking JB.")
    XCTAssertEqual(WorkRouter.askingJBLine(language: nil), "Asking JB.")
    XCTAssertEqual(WorkRouter.askingJBLine(language: "es"), "Le pregunto a JB.")
  }

  func testPollIntervalFastForFiveMinutesThenNormal() {
    let now = Date()
    XCTAssertEqual(JBPollPolicy.interval(pendingSentAt: [now.addingTimeInterval(-10)], now: now), 5)
    XCTAssertEqual(JBPollPolicy.interval(pendingSentAt: [now.addingTimeInterval(-299)], now: now), 5)
    XCTAssertEqual(JBPollPolicy.interval(pendingSentAt: [now.addingTimeInterval(-301)], now: now), 10)
    XCTAssertEqual(JBPollPolicy.interval(pendingSentAt: [now.addingTimeInterval(-900), now.addingTimeInterval(-5)], now: now), 5)
    XCTAssertEqual(JBPollPolicy.interval(pendingSentAt: [], now: now), 10)
  }
}
