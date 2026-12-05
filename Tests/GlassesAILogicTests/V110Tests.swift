import XCTest
@testable import GlassesAILogic

/// Built from Jorge's v1.1.9 unlocked test log of 5 Dec 2026, 9:51 AM Pacific Time.
final class V119LogScoringTests: XCTestCase {
  let phrase = "Hey Ozzy"
  let logLines = [
    "Hey",
    "Hey Kelsey",
    "Hey Elsie",
    "Hey Elsie what",
    "Hey Elsie what do",
    "Hey Elsie what do you",
    "Hey Elsie what do you see",
  ]

  func testBestWindowIsOpenerPlusNameNotBareHey() {
    for line in logLines where line != "Hey" {
      let check = WakeDetection.wakeCheck(in: line, configuredPhrase: phrase)
      XCTAssertTrue(check.openerHeard, line)
      XCTAssertFalse(check.bestWindow.compare("Hey", options: .caseInsensitive) == .orderedSame,
                     "best window for “\(line)” was “\(check.bestWindow)” (score \(check.score)); expected opener + name")
      XCTAssertTrue(WakeDetection.canonical(check.bestWindow).contains("elsie")
                    || WakeDetection.canonical(check.bestWindow).contains("kelsey"),
                    "best window for “\(line)” was “\(check.bestWindow)”")
      XCTAssertGreaterThan(check.score, 0, "score for “\(line)” was 0 (window “\(check.bestWindow)”)")
    }
    let bare = WakeDetection.wakeCheck(in: "Hey", configuredPhrase: phrase)
    XCTAssertTrue(bare.openerHeard)
    XCTAssertEqual(bare.bestWindow, "Hey")
    XCTAssertEqual(bare.score, 0, accuracy: 0.001)
  }

  func testElsieAndKelseyGetAReasonableEESkeletonScore() {
    XCTAssertEqual(WakeVariants.vowelGroupCount("ozzy"), 2)
    XCTAssertEqual(WakeVariants.vowelGroupCount("elsie"), 2)
    XCTAssertEqual(WakeVariants.vowelGroupCount("kelsey"), 2)
    XCTAssertTrue(WakeVariants.endsWithEESound("ozzy"))
    XCTAssertTrue(WakeVariants.endsWithEESound("elsie"))
    XCTAssertTrue(WakeVariants.endsWithEESound("kelsey"))
    let elsie = WakeVariants.tailScore(heard: "elsie", target: "ozzy")
    let kelsey = WakeVariants.tailScore(heard: "kelsey", target: "ozzy")
    XCTAssertGreaterThanOrEqual(elsie, 0.55)
    XCTAssertGreaterThanOrEqual(kelsey, 0.55)
    XCTAssertLessThan(elsie, WakeVariants.matchThreshold)
    XCTAssertLessThan(kelsey, WakeVariants.matchThreshold)
  }
}

final class LearnedAliasLogTests: XCTestCase {
  let phrase = "Hey Ozzy"
  let learned = ["Elsie", "Kelsey"]

  func testLogLinesWakeWithRemainder() {
    let cases: [(String, String)] = [
      ("Hey Kelsey", ""),
      ("Hey Elsie", ""),
      ("Hey Elsie what", "what"),
      ("Hey Elsie what do", "what do"),
      ("Hey Elsie what do you", "what do you"),
      ("Hey Elsie what do you see", "what do you see"),
    ]
    for (said, remainder) in cases {
      let hit = WakeDetection.lastMatch(in: said, configuredPhrase: phrase, learnedNames: learned)
      XCTAssertNotNil(hit, "should wake on “\(said)” once Elsie/Kelsey are learned")
      XCTAssertEqual(hit?.against, phrase)
      XCTAssertEqual(hit?.remainder, remainder, "remainder for “\(said)”")
    }
  }

  func testBareHeyStillDoesNotWake() {
    XCTAssertNil(WakeDetection.lastMatch(in: "Hey", configuredPhrase: phrase, learnedNames: learned))
    XCTAssertNil(WakeDetection.lastMatch(in: "Hey", configuredPhrase: phrase, learnedNames: []))
  }

  func testOrdinarySpeechStillDoesNotWake() {
    for said in ["hey", "Hey", "hey you", "easy", "is he", "hey easy", "the weather is nice today", "hey there", "okay"] {
      XCTAssertNil(WakeDetection.lastMatch(in: said, configuredPhrase: phrase, learnedNames: learned),
                   "false wake on “\(said)”")
    }
  }

  func testNamePartExtraction() {
    XCTAssertEqual(WakeAliasBank.namePart(in: "Hey Elsie what do you see"), "Elsie")
    XCTAssertEqual(WakeAliasBank.namePart(in: "Hey Kelsey"), "Kelsey")
    XCTAssertEqual(WakeAliasBank.namePart(in: "Hey"), nil)
    XCTAssertEqual(UnmatchedOpenerPolicy.followingName(in: "Hey Elsie what"), "Elsie")
    XCTAssertEqual(UnmatchedOpenerPolicy.wait, 1.5, accuracy: 0.01)
  }

  func testBankIsTiedToThePhrase() {
    let bank = WakeAliasBank(phrase: "Hey Ozzy", names: ["Elsie", "Kelsey", "elsie"])
    XCTAssertEqual(bank.names, ["Elsie", "Kelsey"])
    XCTAssertEqual(bank.names(for: "Hey Ozzy"), ["Elsie", "Kelsey"])
    XCTAssertEqual(bank.names(for: "hey ozzy"), ["Elsie", "Kelsey"])
    XCTAssertTrue(bank.names(for: "Hey Jarvis").isEmpty)
    XCTAssertTrue(bank.removing("Elsie").names(for: "Hey Ozzy") == ["Kelsey"])
  }

  func testNearExactLearnedNames() {
    XCTAssertTrue(WakeAliasBank.isNearExact("Elsie", alias: "elsie"))
    XCTAssertTrue(WakeAliasBank.isNearExact("Elsiee", alias: "Elsie"))
    XCTAssertFalse(WakeAliasBank.isNearExact("Easy", alias: "Elsie"))
    XCTAssertFalse(WakeAliasBank.isNearExact("Kelsey", alias: "Elsie"))
  }

  func testContextualStringsIncludeLearnedNames() {
    let ctx = WakeVariants.contextualStrings(for: "Hey Ozzy", learnedNames: ["Elsie", "Kelsey"])
    XCTAssertTrue(ctx.contains { WakeWordMatcher.normalize($0) == "elsie" })
    XCTAssertTrue(ctx.contains { WakeDetection.canonical($0) == "heyelsie" })
    XCTAssertTrue(ctx.contains { WakeWordMatcher.normalize($0) == "kelsey" })
  }

  func testStripUsesLearnedNames() {
    XCTAssertEqual(
      WakeDetection.strip("Hey Elsie what do you see", configuredPhrase: "Hey Ozzy", learnedNames: ["Elsie"]),
      "what do you see")
  }
}
