import XCTest
@testable import GlassesAILogic

final class AwakePolicyTests: XCTestCase {
  func testNothingFinishesOrCancelsInsideGrace() {
    // Question words already there + a long "silence" measured from the wake result: still wait inside the grace window.
    XCTAssertEqual(AwakePolicy.tick(age: 0.4, quiet: 5, questionEmpty: false, silenceTimeout: 1.8, nearTaskLimit: false), .wait)
    XCTAssertEqual(AwakePolicy.tick(age: 1.4, quiet: 5, questionEmpty: false, silenceTimeout: 1.8, nearTaskLimit: true), .wait)
    // Wake-only (empty) never cancels early.
    XCTAssertEqual(AwakePolicy.tick(age: 0.2, quiet: 0.2, questionEmpty: true, silenceTimeout: 1.8, nearTaskLimit: false), .wait)
    XCTAssertEqual(AwakePolicy.tick(age: 3.0, quiet: 3.0, questionEmpty: true, silenceTimeout: 1.8, nearTaskLimit: false), .wait)
    XCTAssertEqual(AwakePolicy.tick(age: 7.9, quiet: 7.9, questionEmpty: true, silenceTimeout: 1.8, nearTaskLimit: false), .wait)
  }
  func testEmptyCancelWaitsGracePlusSilencePlusOne() {
    XCTAssertEqual(AwakePolicy.emptyCancelAfter(silenceTimeout: 1.8), 8)
    XCTAssertEqual(AwakePolicy.emptyCancelAfter(silenceTimeout: 4.0), 8)   // never below 8 s (silence is capped at 3 s -> 5.5)
    XCTAssertEqual(AwakePolicy.emptyCancelAfter(silenceTimeout: 8.0), 8)
    if case .cancel = AwakePolicy.tick(age: 8.1, quiet: 8.1, questionEmpty: true, silenceTimeout: 1.8, nearTaskLimit: false) {} else { XCTFail() }
  }
  func testFinishAfterSilenceOnlyOncePastGrace() {
    if case .finish = AwakePolicy.tick(age: 3, quiet: 1.9, questionEmpty: false, silenceTimeout: 1.8, nearTaskLimit: false) {} else { XCTFail() }
    XCTAssertEqual(AwakePolicy.tick(age: 3, quiet: 1.0, questionEmpty: false, silenceTimeout: 1.8, nearTaskLimit: false), .wait)
    if case .finish = AwakePolicy.tick(age: 26, quiet: 0.1, questionEmpty: false, silenceTimeout: 1.8, nearTaskLimit: false) {} else { XCTFail() }
    if case .finish = AwakePolicy.tick(age: 56, quiet: 0.5, questionEmpty: false, silenceTimeout: 1.8, nearTaskLimit: true) {} else { XCTFail() }
  }

  func testNonSourceRecognizerEndingIsIgnored() {
    // Question comes from English; Spanish ends (error or final) → ignore.
    XCTAssertEqual(AwakePolicy.slotEnded(ended: "es-MX", source: "en-US", running: ["en-US"], questionEmpty: true), .ignoreNonSource)
    XCTAssertEqual(AwakePolicy.slotEnded(ended: "es-MX", source: "en-US", running: ["en-US"], questionEmpty: false), .ignoreNonSource)
    // …even if the Spanish end is the only other event while English also listed running.
    XCTAssertEqual(AwakePolicy.slotEnded(ended: "en-US", source: "es-MX", running: ["es-MX", "en-US"], questionEmpty: true), .ignoreNonSource)
  }
  func testSourceEndingSwitchesToTheOtherRecognizerWhenNoWordsYet() {
    XCTAssertEqual(AwakePolicy.slotEnded(ended: "en-US", source: "en-US", running: ["es-MX"], questionEmpty: true), .switchSource(to: "es-MX"))
  }
  func testSourceEndingWithWordsUsesThem() {
    XCTAssertEqual(AwakePolicy.slotEnded(ended: "en-US", source: "en-US", running: ["es-MX"], questionEmpty: false), .useQuestion)
    XCTAssertEqual(AwakePolicy.slotEnded(ended: "en-US", source: "en-US", running: [], questionEmpty: false), .useQuestion)
  }
  func testNothingLeft() {
    XCTAssertEqual(AwakePolicy.slotEnded(ended: "en-US", source: "en-US", running: [], questionEmpty: true), .noneLeft)
    XCTAssertEqual(AwakePolicy.slotEnded(ended: "en-US", source: nil, running: [], questionEmpty: true), .noneLeft)
  }

  func testAllEndedRestartsInsteadOfCancelling() {
    // The "drop right away" case: everything ended 0.3 s after the wake phrase, no words yet.
    XCTAssertEqual(AwakePolicy.allEnded(age: 0.3, questionEmpty: true, restartsUsed: 0, silenceTimeout: 1.8), .restartRecognizers)
    XCTAssertEqual(AwakePolicy.allEnded(age: 4, questionEmpty: true, restartsUsed: 12, silenceTimeout: 1.8), .restartRecognizers)
    XCTAssertEqual(AwakePolicy.allEnded(age: 1, questionEmpty: false, restartsUsed: 0, silenceTimeout: 1.8), .useQuestion)
    if case .cancel = AwakePolicy.allEnded(age: 2, questionEmpty: true, restartsUsed: 30, silenceTimeout: 1.8) {} else { XCTFail() }
    if case .cancel = AwakePolicy.allEnded(age: 8.5, questionEmpty: true, restartsUsed: 0, silenceTimeout: 1.8) {} else { XCTFail() }
  }

  func testErrorClassification() {
    XCTAssertTrue(RecognizerErrorPolicy.isBenign(domain: "kAFAssistantErrorDomain", code: 1110))   // no speech
    XCTAssertTrue(RecognizerErrorPolicy.isBenign(domain: "kAFAssistantErrorDomain", code: 216))
    XCTAssertTrue(RecognizerErrorPolicy.isBenign(domain: "kAFAssistantErrorDomain", code: 203))
    XCTAssertFalse(RecognizerErrorPolicy.isBenign(domain: "kAFAssistantErrorDomain", code: 1101))
    XCTAssertFalse(RecognizerErrorPolicy.isBenign(domain: nil, code: nil))
    XCTAssertEqual(RecognizerErrorPolicy.describe(domain: "kAFAssistantErrorDomain", code: 1110), "kAFAssistantErrorDomain#1110")
  }
  func testDualModeDropsAFlakyRecognizerButNeverTheLastOne() {
    XCTAssertFalse(RecognizerErrorPolicy.shouldDrop(hardErrorsInWindow: 1, activeRecognizers: 2))
    XCTAssertTrue(RecognizerErrorPolicy.shouldDrop(hardErrorsInWindow: 2, activeRecognizers: 2))
    XCTAssertFalse(RecognizerErrorPolicy.shouldDrop(hardErrorsInWindow: 5, activeRecognizers: 1))
  }
}
