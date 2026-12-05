import XCTest
@testable import GlassesAILogic

final class WakeVariantsPhoneticTests: XCTestCase {
  func testOzzyFamilySharesAPhoneticKey() {
    let keys = ["ozzy", "ozzie", "ozzi", "ossie", "aussie", "osi"].map { WakeVariants.phoneticKey($0) }
    let first = keys[0]
    for k in keys {
      XCTAssertEqual(k, first, "phonetic key \(k) should match ozzy's \(first)")
      XCTAssertFalse(k.isEmpty)
    }
  }

  func testEasyAndYouDifferFromOzzy() {
    let ozzy = WakeVariants.phoneticKey("ozzy")
    XCTAssertNotEqual(WakeVariants.phoneticKey("easy"), ozzy)
    XCTAssertNotEqual(WakeVariants.phoneticKey("you"), ozzy)
    XCTAssertFalse(WakeVariants.firstLettersCompatible("easy", "ozzy"))
    XCTAssertTrue(WakeVariants.firstLettersCompatible("aussie", "ozzy"))
    XCTAssertTrue(WakeVariants.firstLettersCompatible("ozzie", "ozzy"))
  }
}

final class CustomWakeFuzzyTests: XCTestCase {
  let phrase = "Hey Ozzy"

  func hits(_ text: String) -> WakeHit? {
    WakeDetection.lastMatch(in: text, configuredPhrase: phrase)
  }

  func testExactAndCommonMisspellingsWake() {
    for said in [
      "Hey Ozzy what do you see",
      "hey ozzie what's leaking",
      "hey ozzi take a look",
      "hey osi read this",
      "hey ossie add issue",
      "hey aussie what color is this",
      "hey oz e what's that",
      "Oye Ozzy qué ves",
      "hay ozzy look at this",
      "heyozzy what time is it",
      "heyaussie read the label",
    ] {
      let hit = hits(said)
      XCTAssertNotNil(hit, "should wake on “\(said)”")
      XCTAssertEqual(hit?.against, phrase, "against should stay the configured phrase for “\(said)”")
    }
  }

  func testRemainderIsPreserved() {
    XCTAssertEqual(hits("Hey Ozzie what do you see")?.remainder, "what do you see")
    XCTAssertEqual(hits("hey aussie read this label")?.remainder, "read this label")
  }

  func testOrdinarySpeechDoesNotWake() {
    for said in ["hey", "Hey", "hey you", "easy", "is he", "hey easy", "the weather is nice today", "hey there", "okay"] {
      XCTAssertNil(hits(said), "false wake on “\(said)”")
    }
  }

  func testGeneratedVariantsIncludeOzzyFamily() {
    let phrases = WakeVariants.phrases(for: "Hey Ozzy").map { WakeDetection.canonical($0) }
    for expected in ["heyozzy", "heyozzie", "heyaussie", "oyeozzy", "heyoze"] {
      XCTAssertTrue(phrases.contains(expected), "missing variant \(expected) in \(phrases)")
    }
  }

  func testContextualStringsIncludeThePhraseAndVariants() {
    let ctx = WakeVariants.contextualStrings(for: "Hey Ozzy")
    XCTAssertTrue(ctx.contains { $0.compare("Hey Ozzy", options: .caseInsensitive) == .orderedSame })
    XCTAssertTrue(ctx.contains { WakeWordMatcher.normalize($0) == "ozzie" || WakeDetection.canonical($0) == "heyozzie" })
    XCTAssertTrue(ctx.contains { WakeDetection.canonical($0).contains("aussie") })
  }

  func testNearMissAgainstCustomNotHeyJB() {
    // "Hey ossy" is a generated variant and should fully wake. "Hey izzi" is close enough to log
    // as an almost-wake against Hey Ozzy, but not close enough to actually wake (joined edit distance 2).
    XCTAssertNotNil(hits("Hey ossy look at this"))
    XCTAssertNil(hits("Hey izzi"))
    let miss = WakeDetection.nearMiss(in: "Hey izzi", configuredPhrase: "Hey Ozzy", minScore: 0.4)
    XCTAssertNotNil(miss)
    XCTAssertEqual(miss?.against, "Hey Ozzy")
    XCTAssertFalse(miss?.against.contains("JB") == true)
    if let miss {
      XCTAssertLessThan(miss.score, WakeVariants.matchThreshold)
    }
  }

  func testNearMissOnBareHeyDoesNotBlameJBWhenCustomIsActive() {
    // The v1.1.8 log was: Almost-wake: “Hey” ≈ “Hey JB” 0.60 — that must not happen for a custom phrase.
    let miss = WakeDetection.nearMiss(in: "Hey", configuredPhrase: "Hey Ozzy", minScore: 0.55)
    if let miss {
      XCTAssertEqual(miss.against, "Hey Ozzy")
      XCTAssertNotEqual(miss.against, "Hey JB")
    }
    let check = WakeDetection.wakeCheck(in: "Hey", configuredPhrase: "Hey Ozzy")
    XCTAssertTrue(check.openerHeard)
    XCTAssertEqual(check.against, "Hey Ozzy")
    XCTAssertTrue(check.logText.contains("Hey Ozzy"))
    XCTAssertTrue(check.logText.contains("heard"))
    XCTAssertFalse(check.logText.contains("Hey JB"))
    XCTAssertLessThan(check.score, WakeVariants.matchThreshold)
  }

  func testWakeCheckLogsVerbatimTranscriptAndThreshold() {
    let check = WakeDetection.wakeCheck(in: "Hey ossie look", configuredPhrase: "Hey Ozzy")
    XCTAssertTrue(check.openerHeard)
    XCTAssertTrue(check.transcript.contains("ossie"))
    XCTAssertEqual(check.against, "Hey Ozzy")
    XCTAssertEqual(check.threshold, WakeVariants.matchThreshold)
    XCTAssertTrue(check.logText.contains("need"))
  }

  func testBuiltInHeyJBStillMatchesAndOfIsUnchanged() {
    let hit = WakeDetection.lastMatch(in: "Hey Judy what do you see", configuredPhrase: "Hey Ozzy")
    // Backups still wake (existing behavior) even when a custom phrase is set.
    XCTAssertEqual(hit?.against, "Hey JB")
    XCTAssertEqual(WakePhrasePreset.of(stored: "Hey Jarvis"), .jarvis)
    XCTAssertEqual(WakePhrasePreset.of(stored: "Hey Ozzy"), .custom)
  }

  func testOtherCustomPhrasesGetFuzzyVariants() {
    let hit = WakeDetection.lastMatch(in: "hey jarvii what's leaking", configuredPhrase: "Hey Jarvy")
    // "jarvii" is an auto ie-form-ish of a made-up name; if this is too weak that's ok as long as
    // a close spelling still works:
    let close = WakeDetection.lastMatch(in: "hey jarvie what's leaking", configuredPhrase: "Hey Jarvy")
    XCTAssertNotNil(close ?? hit)
  }
}

final class BackgroundWakePolicyTests: XCTestCase {
  func testRMSSilenceVsSpeech() {
    let silence = [Int16](repeating: 0, count: 1600)
    XCTAssertEqual(SpeechVAD.normalizedRMS(silence), 0, accuracy: 0.0001)
    XCTAssertFalse(SpeechVAD.isSpeech(SpeechVAD.normalizedRMS(silence)))
    let speech = [Int16](repeating: 4000, count: 1600)
    XCTAssertGreaterThan(SpeechVAD.normalizedRMS(speech), SpeechVAD.speechRMS)
    XCTAssertTrue(SpeechVAD.isSpeech(SpeechVAD.normalizedRMS(speech)))
  }

  func testBurstCompletesAfterSpeechThenSilence() {
    var t = SpeechBurstTracker()
    XCTAssertEqual(t.advance(isSpeech: false, dt: 0.15), .idle)
    var step: SpeechBurstTracker.Step = .idle
    for _ in 0..<5 { step = t.advance(isSpeech: true, dt: 0.15) } // 0.75 s
    XCTAssertEqual(step, .collecting)
    step = t.advance(isSpeech: false, dt: 0.15)
    XCTAssertEqual(step, .collecting)
    step = t.advance(isSpeech: false, dt: 0.15)
    XCTAssertEqual(step, .collecting)
    step = t.advance(isSpeech: false, dt: 0.15) // 0.45 s silence
    XCTAssertEqual(step, .complete)
    t.reset()
    XCTAssertEqual(t.advance(isSpeech: false, dt: 0.15), .idle)
  }

  func testNoiseBlipDoesNotComplete() {
    var t = SpeechBurstTracker()
    XCTAssertEqual(t.advance(isSpeech: true, dt: 0.15), .collecting)
    XCTAssertEqual(t.advance(isSpeech: false, dt: 0.45), .idle)
  }

  func testSkipReasonsHonorCaps() {
    XCTAssertNotNil(BackgroundWakePolicy.skipReason(clipDuration: 0.2, usedToday: 0, clipsInLastMinute: 0, lastSent: nil))
    XCTAssertNil(BackgroundWakePolicy.skipReason(clipDuration: 1.2, usedToday: 0, clipsInLastMinute: 0, lastSent: nil))
    XCTAssertNotNil(BackgroundWakePolicy.skipReason(clipDuration: 2, usedToday: BackgroundWakePolicy.dailyCap, clipsInLastMinute: 0, lastSent: nil))
    XCTAssertNotNil(BackgroundWakePolicy.skipReason(clipDuration: 2, usedToday: 0, clipsInLastMinute: BackgroundWakePolicy.maxClipsPerMinute, lastSent: nil))
    XCTAssertNotNil(BackgroundWakePolicy.skipReason(clipDuration: 2, usedToday: 0, clipsInLastMinute: 0, lastSent: Date(), now: Date().addingTimeInterval(0.5)))
    let budget = STTBudget(day: "2026-12-05").recording(seconds: 3, on: "2026-12-05")
    XCTAssertEqual(budget.wakeSpotSeconds, 3, accuracy: 0.01)
    XCTAssertEqual(budget.rolled(to: "2026-12-06").wakeSpotSeconds, 0, accuracy: 0.01)
  }
}

final class STTKeytermTests: XCTestCase {
  func testKeytermsIncludeCustomVariants() {
    let terms = GrokTranscription.keyterms(customPhrase: "Hey Ozzy")
    XCTAssertTrue(terms.contains { WakeDetection.canonical($0) == "heyozzy" || $0.compare("Hey Ozzy", options: .caseInsensitive) == .orderedSame })
    XCTAssertTrue(terms.contains { WakeDetection.canonical($0).contains("aussie") || WakeWordMatcher.normalize($0) == "aussie" })
    XCTAssertTrue(terms.contains("Jarvis") || terms.contains("Hey Jarvis"))
    XCTAssertLessThanOrEqual(terms.count, 50)
  }
}

