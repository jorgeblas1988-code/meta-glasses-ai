import XCTest
@testable import GlassesAILogic

final class CommandNoiseTests: XCTestCase {
  func testStripsLeadingNoise() {
    XCTAssertEqual(CommandNoise.strip("a start the punch list"), "start the punch list")
    XCTAssertEqual(CommandNoise.strip("uh, um ok done"), "done")
    XCTAssertEqual(CommandNoise.strip("pues listo"), "listo")
    XCTAssertEqual(CommandNoise.strip("o sea terminado"), "terminado")
    XCTAssertEqual(CommandNoise.strip("este eh and ya terminé"), "ya terminé")
    XCTAssertEqual(CommandNoise.strip("hey JB done"), "done")
    XCTAssertEqual(CommandNoise.strip("JB undo"), "undo")
    XCTAssertEqual(CommandNoise.strip("hey jay bee, undo"), "undo")
    XCTAssertEqual(CommandNoise.strip("oye jota be deshacer"), "deshacer")
    XCTAssertEqual(CommandNoise.strip("start punch list"), "start punch list")
    XCTAssertEqual(CommandNoise.strip("uh"), "")
  }
}

final class NoisyCommandTests: XCTestCase {
  func testMisheardStartPunchList() {
    XCTAssertEqual(PunchCommandParser.classify("a start the punch list"), .start(title: nil))
    XCTAssertEqual(PunchCommandParser.classify("Uh, start a punch list"), .start(title: nil))
    XCTAssertEqual(PunchCommandParser.classify("and start the punch list Costco Murrieta"), .start(title: "costco murrieta"))
    XCTAssertEqual(PunchCommandParser.classify("hey JB start punch list"), .start(title: nil))
    XCTAssertTrue(PunchCommandParser.containsStartPhrase("a start the punch list"))
  }
  func testSpanishStartVariants() {
    for p in ["empezar la lista", "iniciar lista de pendientes", "iniciar la lista de pendientes", "comenzar una lista",
              "empezar punch list", "pues empezar la lista", "este iniciar lista", "o sea iniciar la lista de pendientes"] {
      XCTAssertEqual(PunchCommandParser.classify(p), .start(title: nil), p)
    }
    XCTAssertEqual(PunchCommandParser.classify("empezar la lista Costco"), .start(title: "costco"))
  }
  func testEnglishArticlesStillStart() {
    for p in ["start punch list", "start a punch list", "start the punch list", "begin the punch list", "open punch list", "start my punch list"] {
      XCTAssertEqual(PunchCommandParser.classify(p), .start(title: nil), p)
    }
  }
  func testNoisyOtherCommands() {
    XCTAssertEqual(PunchCommandParser.classify("uh done"), .done)
    XCTAssertEqual(PunchCommandParser.classify("pues listo"), .done)
    XCTAssertEqual(PunchCommandParser.classify("a undo"), .undoLast)
    XCTAssertEqual(PunchCommandParser.classify("este deshacer"), .undoLast)
    XCTAssertEqual(PunchCommandParser.classify("ok stop punch list"), .stop)
    XCTAssertEqual(PunchCommandParser.classify("eh cancelar"), .stop)
  }
  func testItemsKeepTheirOriginalWords() {
    XCTAssertEqual(PunchCommandParser.classify("a broken head at station 3"), .item("a broken head at station 3"))
    XCTAssertEqual(PunchCommandParser.classify("and the valve is leaking"), .item("and the valve is leaking"))
    XCTAssertEqual(PunchCommandParser.classify("un aspersor roto"), .item("un aspersor roto"))
  }
  func testNoisyTellJB() {
    XCTAssertEqual(AssistantIntent.tellJBText(from: "uh tell JB to order heads"), "to order heads")
    XCTAssertEqual(AssistantIntent.tellJBText(from: "pues dile a JB que venga"), "que venga")
    XCTAssertEqual(AssistantIntent.tellJBText(from: "hey JB tell JB hi"), "hi")
    XCTAssertNil(AssistantIntent.tellJBText(from: "uh what time is it"))
  }
}

final class PhotoCueTests: XCTestCase {
  func testNeedsPhoto() {
    for q in ["what am I looking at", "what is this", "What's that?", "read this sign", "describe what you see", "what color is the box",
              "how many heads are there", "take a photo", "add issue controller A station 3 leaking",
              "qué es esto", "¿Qué estoy viendo?", "lee esto", "de qué color es", "cuántos hay", "agregar problema estación 5"] {
      XCTAssertTrue(PhotoCue.needsPhoto(q), q)
    }
  }
  func testNoPhotoForPlainQuestions() {
    for q in ["what time is it in Oaxaca", "tell me a joke", "qué hora es en Oaxaca", "dile a JB que venga", "cuánto es dos más dos".replacingOccurrences(of: "cuánto", with: "cuanto"),
              "remind me to call Craig tomorrow", "what is the capital of France"] {
      XCTAssertFalse(PhotoCue.needsPhoto(q), q)
    }
  }
}

final class APIKeyProblemTests: XCTestCase {
  func testRejection() {
    XCTAssertTrue(APIKeyProblem.isKeyRejection(status: 400, message: "Incorrect API key provided: xai-****."))
    XCTAssertTrue(APIKeyProblem.isKeyRejection(status: 401, message: "whatever"))
    XCTAssertTrue(APIKeyProblem.isKeyRejection(status: 403, message: ""))
    XCTAssertFalse(APIKeyProblem.isKeyRejection(status: 400, message: "Invalid image format"))
    XCTAssertFalse(APIKeyProblem.isKeyRejection(status: 429, message: "api key quota"))
    XCTAssertFalse(APIKeyProblem.isKeyRejection(status: 500, message: "oops"))
  }
  func testMessages() {
    XCTAssertEqual(APIKeyProblem.statusLine(provider: "xAI"), "xAI key rejected - paste a new key in Settings")
    XCTAssertTrue(APIKeyProblem.spokenLine(provider: "xAI").contains("paste a new key"))
  }
}

final class TimeContextTests: XCTestCase {
  func testDescription() {
    let tz = TimeZone(identifier: "America/Los_Angeles")!
    // 2026-12-04 23:22:00 UTC = 3:22 PM PST
    let date = Date(timeIntervalSince1970: 1_796_426_520)
    let d = TimeContext.description(for: date, timeZone: tz)
    XCTAssertTrue(d.hasPrefix("Friday, Dec 4, 2026, 3:22 PM"), d)
    XCTAssertTrue(d.hasSuffix("(America/Los_Angeles)"), d)
  }
  func testPromptGetsFreshClock() {
    let tz = TimeZone(identifier: "America/Los_Angeles")!
    let p = TimeContext.addingTo("Base prompt.", date: Date(timeIntervalSince1970: 1_796_426_520), timeZone: tz)
    XCTAssertTrue(p.hasPrefix("Base prompt."))
    XCTAssertTrue(p.contains("Friday, Dec 4, 2026"))
    XCTAssertTrue(p.contains("time-zone conversions"))
    XCTAssertTrue(TimeContext.addingTo("", timeZone: tz).contains("current local date and time"))
  }
}
