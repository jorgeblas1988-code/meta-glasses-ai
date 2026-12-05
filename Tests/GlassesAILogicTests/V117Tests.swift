import XCTest
@testable import GlassesAILogic

final class APIBusyTests: XCTestCase {
  func testCapacityMessagesAndStatuses() {
    XCTAssertTrue(APIBusy.isCapacity(status: 429, message: "The model is currently at capacity due to high demand. Please use a service account with priority processing."))
    XCTAssertTrue(APIBusy.isCapacity(status: 503, message: "overloaded"))
    XCTAssertTrue(APIBusy.isCapacity(status: 529, message: "try again later"))
    XCTAssertTrue(APIBusy.isCapacity(status: 200, message: "model is currently at capacity"))
    XCTAssertFalse(APIBusy.isCapacity(status: 401, message: "Incorrect API key"))
    XCTAssertFalse(APIBusy.isCreditOrBilling(status: 429, message: "The model is currently at capacity due to high demand"))
  }

  func testCreditOnlyWhenItReallyIsBilling() {
    XCTAssertTrue(APIBusy.isCreditOrBilling(status: 429, message: "You exceeded your current quota, please go to billing."))
    XCTAssertTrue(APIBusy.isCreditOrBilling(status: 402, message: "insufficient_quota"))
    XCTAssertTrue(APIBusy.isCreditOrBilling(status: 400, message: "out of credits"))
    XCTAssertFalse(APIBusy.isCreditOrBilling(status: 429, message: "rate limit exceeded, capacity"))
    XCTAssertFalse(APIBusy.isCapacity(status: 429, message: "insufficient_quota"))
  }

  func testFallbackAndRetryDelays() {
    XCTAssertEqual(APIBusy.retryDelays, [1.5, 4.0])
    XCTAssertEqual(APIBusy.fallbackModel(for: "grok-4.7"), "grok-4-fast")
    XCTAssertNil(APIBusy.fallbackModel(for: "grok-4-fast"))
    XCTAssertNil(APIBusy.fallbackModel(for: "gpt-6.1-terra"))
  }

  func testSpokenLinesAndURLStrip() {
    XCTAssertEqual(APIBusy.busyLine(language: "en"), "Grok is busy right now, try again in a minute.")
    XCTAssertTrue(APIBusy.busyLine(language: "es").contains("ocupado"))
    XCTAssertTrue(APIBusy.creditLine(language: "en").lowercased().contains("credit"))
    XCTAssertEqual(APIBusy.stripURLs("See https://console.x.ai/team/billing for details."), "See for details.")
  }
}

final class AudioOutputGuardTests: XCTestCase {
  func testSpeakerVsGlasses() {
    XCTAssertTrue(AudioOutputGuard.isBuiltInSpeaker(portType: "Speaker"))
    XCTAssertTrue(AudioOutputGuard.isBuiltInSpeaker(portType: "BuiltInSpeaker"))
    XCTAssertFalse(AudioOutputGuard.isBuiltInSpeaker(portType: "BluetoothHFP"))
    XCTAssertTrue(AudioOutputGuard.isGlassesPort(portName: "Meta Glasses 07F3", portType: "BluetoothHFP"))
    XCTAssertTrue(AudioOutputGuard.needsReroute(outputPortType: "Speaker", glassesConnected: true))
    XCTAssertFalse(AudioOutputGuard.needsReroute(outputPortType: "BluetoothHFP", glassesConnected: true))
    XCTAssertFalse(AudioOutputGuard.needsReroute(outputPortType: "Speaker", glassesConnected: false))
  }
}

final class STTSupportTests: XCTestCase {
  func testParseAndCost() throws {
    let r = try GrokTranscription.parse(Data("""
    {"text":"Hey Jarvis, what do you see?","duration":8.2,"words":[]}
    """.utf8))
    XCTAssertEqual(r.text, "Hey Jarvis, what do you see?")
    XCTAssertEqual(r.duration, 8.2, accuracy: 0.01)
    let cost = GrokTranscription.estimatedCost(duration: 8.2)
    XCTAssertEqual(cost, 8.2 / 3600 * 0.10, accuracy: 0.0000001)
    XCTAssertTrue(GrokTranscription.costSummary(duration: 8.2).contains("8.2 s"))
    XCTAssertTrue(GrokTranscription.costSummary(duration: 8.2).contains("$0.00"))
    XCTAssertThrowsError(try GrokTranscription.parse(Data("{\"text\":\"\"}".utf8)))
  }

  func testWAVHeader() {
    let wav = WaveFile.pcm16(samples: [0, 1, -1, 32], sampleRate: 16_000)
    XCTAssertEqual(String(bytes: wav.prefix(4), encoding: .ascii), "RIFF")
    XCTAssertEqual(wav.count, 44 + 8)
    XCTAssertEqual(WaveFile.duration(sampleCount: 16_000, sampleRate: 16_000), 1, accuracy: 0.001)
  }
}

final class WakeDetectionTests: XCTestCase {
  let configured = "Hey Jarvis"

  func testDefaultAndPresets() {
    XCTAssertEqual(WakePhrasePreset.defaultPhrase, "Hey Jarvis")
    XCTAssertEqual(WakePhrasePreset.of(stored: "Hey Jarvis"), .jarvis)
    XCTAssertEqual(WakePhrasePreset.of(stored: "hey jb"), .heyJB)
    XCTAssertEqual(WakePhrasePreset.of(stored: "JB listen"), .jbListen)
    XCTAssertEqual(WakePhrasePreset.of(stored: "Okay computer"), .custom)
  }

  func testJarvisAndSpanishOpener() {
    let a = WakeDetection.lastMatch(in: "Hey Jarvis, what do you see", configuredPhrase: configured)
    XCTAssertEqual(a?.remainder, "what do you see")
    XCTAssertEqual(a?.opener, .english)
    let b = WakeDetection.lastMatch(in: "Oye Jarvis qué ves", configuredPhrase: configured)
    XCTAssertEqual(b?.remainder.lowercased().contains("ves") , true)
    XCTAssertEqual(b?.opener, .spanish)
    let c = WakeDetection.lastMatch(in: "hey jervis what color is this", configuredPhrase: configured)
    XCTAssertEqual(c?.remainder, "what color is this")
    let d = WakeDetection.lastMatch(in: "hey jarvas take a look", configuredPhrase: configured)
    XCTAssertEqual(d?.remainder, "take a look")
    let e = WakeDetection.lastMatch(in: "a jarvis what's leaking", configuredPhrase: configured)
    XCTAssertEqual(e?.remainder, "what's leaking")
  }

  func testTravisOnlyWithAQuestion() {
    XCTAssertNil(WakeDetection.lastMatch(in: "hey travis", configuredPhrase: configured))
    let hit = WakeDetection.lastMatch(in: "hey travis what do you see", configuredPhrase: configured)
    XCTAssertEqual(hit?.remainder, "what do you see")
    XCTAssertEqual(hit?.against, "Hey Jarvis")
  }

  func testHeyJBStillWorksAsBackup() {
    let hit = WakeDetection.lastMatch(in: "Hey Judy what do you see", configuredPhrase: configured)
    XCTAssertEqual(hit?.remainder, "what do you see")
    XCTAssertEqual(hit?.against, "Hey JB")
    XCTAssertEqual(WakeDetection.strip("Hey Judy what do you see", configuredPhrase: configured), "what do you see")
    XCTAssertEqual(WakeDetection.lastMatch(in: "hey jay bee read this label", configuredPhrase: configured)?.remainder, "read this label")
    XCTAssertEqual(WakeDetection.lastMatch(in: "oye jota be qué es esto", configuredPhrase: configured)?.opener, .spanish)
  }

  func testBabyOnlyAtStartWithMoreWords() {
    XCTAssertNil(WakeDetection.lastMatch(in: "baby", configuredPhrase: configured))
    XCTAssertNil(WakeDetection.lastMatch(in: "is there a baby here", configuredPhrase: configured))
    XCTAssertEqual(WakeDetection.lastMatch(in: "Baby what do you see", configuredPhrase: configured)?.remainder, "what do you see")
  }

  func testLocales() {
    XCTAssertEqual(WakeDetection.wakeLocaleID(settingsLocaleID: "en+es"), "en-US")
    XCTAssertEqual(WakeDetection.wakeLocaleID(settingsLocaleID: "es-MX"), "es-MX")
    XCTAssertEqual(WakeDetection.questionLocaleID(settingsLocaleID: "en+es", opener: .spanish), "es-MX")
    XCTAssertEqual(WakeDetection.questionLocaleID(settingsLocaleID: "en+es", opener: .english), "en-US")
    XCTAssertEqual(WakeDetection.questionLocaleID(settingsLocaleID: "es-ES", opener: .english), "es-ES")
  }

  func testNearMissLogsAScore() {
    let miss = WakeDetection.nearMiss(in: "hey judi what", configuredPhrase: "Hey JB", minScore: 0.4)
    XCTAssertNotNil(miss)
    XCTAssertGreaterThan(miss!.score, 0.5)
    XCTAssertTrue(miss!.logText.contains("≈"))
  }

  func testQuestionQuality() {
    XCTAssertTrue(QuestionQuality.isTooShort("what"))
    XCTAssertTrue(QuestionQuality.isTooShort(WakeDetection.strip("Baby what", configuredPhrase: "Hey Jarvis")))
    XCTAssertTrue(QuestionQuality.isTooShort("yeah"))
    XCTAssertTrue(QuestionQuality.isTooShort(""))
    XCTAssertFalse(QuestionQuality.isTooShort("what do you see"))
    XCTAssertFalse(QuestionQuality.isTooShort("qué es esto"))
    XCTAssertEqual(QuestionQuality.prefer(current: "what do you see", incoming: "Baby what"), "what do you see")
    XCTAssertEqual(QuestionQuality.prefer(current: "what do", incoming: "what do you see"), "what do you see")
    XCTAssertEqual(QuestionQuality.didntCatchLine(language: "en"), "Sorry, I didn't catch that.")
    XCTAssertTrue(QuestionQuality.didntCatchLine(language: "es").lowercased().contains("perdón") || QuestionQuality.didntCatchLine(language: "es").lowercased().contains("perdon") || QuestionQuality.didntCatchLine(language: "es").contains("escuché") || QuestionQuality.didntCatchLine(language: "es").contains("escuche"))
  }
}


final class WakePhraseChoiceTests: XCTestCase {
  func testSelectingCustomStaysCustomAndClearsBuiltInPhrase() {
    let start = WakePhraseChoice.load(presetRaw: WakePhrasePreset.jarvis.rawValue, phrase: "Hey Jarvis", customPhrase: "")
    let next = start.selecting(.custom)
    XCTAssertEqual(next.preset, .custom)
    XCTAssertEqual(next.phrase, "")
    XCTAssertEqual(next.customPhrase, "")
    XCTAssertTrue(next.showsCustomField)
    XCTAssertFalse(next.canStartListening)
    // Reloading the same stored values keeps Custom — the picker does not snap back.
    let reloaded = WakePhraseChoice.load(presetRaw: next.preset.rawValue, phrase: next.phrase, customPhrase: next.customPhrase)
    XCTAssertEqual(reloaded.preset, .custom)
    XCTAssertEqual(reloaded.phrase, "")
    XCTAssertTrue(reloaded.showsCustomField)
  }

  func testTypedCustomPhrasePersistsAndReloads() {
    let start = WakePhraseChoice.load(presetRaw: WakePhrasePreset.jarvis.rawValue, phrase: "Hey Jarvis", customPhrase: "")
    let typed = start.selecting(.custom).updatingCustom("Okay computer")
    XCTAssertEqual(typed.preset, .custom)
    XCTAssertEqual(typed.phrase, "Okay computer")
    XCTAssertEqual(typed.customPhrase, "Okay computer")
    XCTAssertTrue(typed.canStartListening)
    let reloaded = WakePhraseChoice.load(presetRaw: "custom", phrase: "Okay computer", customPhrase: "Okay computer")
    XCTAssertEqual(reloaded.preset, .custom)
    XCTAssertEqual(reloaded.phrase, "Okay computer")
    XCTAssertEqual(reloaded.customPhrase, "Okay computer")
  }

  func testEmptyCustomDoesNotRevertToBuiltIn() {
    let empty = WakePhraseChoice(preset: .custom, phrase: "", customPhrase: "")
    let reloaded = WakePhraseChoice.load(presetRaw: "custom", phrase: "", customPhrase: "")
    XCTAssertEqual(reloaded, empty)
    XCTAssertEqual(reloaded.preset, .custom)
    XCTAssertFalse(reloaded.canStartListening)
    // A leftover built-in listening phrase must not be kept while the UI says Custom.
    let leftover = WakePhraseChoice.load(presetRaw: "custom", phrase: "Hey Jarvis", customPhrase: "")
    XCTAssertEqual(leftover.preset, .custom)
    XCTAssertEqual(leftover.phrase, "")
    XCTAssertEqual(leftover.customPhrase, "")
  }

  func testCustomPhraseMatchingABuiltInStaysCustom() {
    let typed = WakePhraseChoice(preset: .custom, phrase: "", customPhrase: "").updatingCustom("Hey Jarvis")
    XCTAssertEqual(typed.preset, .custom)
    XCTAssertEqual(typed.phrase, "Hey Jarvis")
    XCTAssertTrue(typed.showsCustomField)
    let reloaded = WakePhraseChoice.load(presetRaw: "custom", phrase: "Hey Jarvis", customPhrase: "Hey Jarvis")
    XCTAssertEqual(reloaded.preset, .custom)
    XCTAssertEqual(reloaded.phrase, "Hey Jarvis")
    XCTAssertTrue(reloaded.showsCustomField)
  }

  func testBuiltInPresetsSetAndPersistTheirPhrase() {
    let custom = WakePhraseChoice(preset: .custom, phrase: "Okay computer", customPhrase: "Okay computer")
    for preset in [WakePhrasePreset.jarvis, .heyJB, .jbListen] {
      let next = custom.selecting(preset)
      XCTAssertEqual(next.preset, preset)
      XCTAssertEqual(next.phrase, preset.phrase)
      XCTAssertFalse(next.showsCustomField)
      XCTAssertTrue(next.canStartListening)
      // Previously typed custom text is kept so Custom can restore it.
      XCTAssertEqual(next.customPhrase, "Okay computer")
      let reloaded = WakePhraseChoice.load(presetRaw: preset.rawValue, phrase: next.phrase, customPhrase: next.customPhrase)
      XCTAssertEqual(reloaded.preset, preset)
      XCTAssertEqual(reloaded.phrase, preset.phrase)
      XCTAssertFalse(reloaded.showsCustomField)
    }
    // Switching back to Custom restores the typed phrase.
    let back = custom.selecting(.jarvis).selecting(.custom)
    XCTAssertEqual(back.preset, .custom)
    XCTAssertEqual(back.phrase, "Okay computer")
  }

  func testLoadWithoutPresetInfersFromStoredPhrase() {
    XCTAssertEqual(WakePhraseChoice.load(presetRaw: nil, phrase: "Hey Jarvis", customPhrase: nil).preset, .jarvis)
    XCTAssertEqual(WakePhraseChoice.load(presetRaw: nil, phrase: "hey jb", customPhrase: nil).preset, .heyJB)
    XCTAssertEqual(WakePhraseChoice.load(presetRaw: nil, phrase: "JB listen", customPhrase: nil).preset, .jbListen)
    let custom = WakePhraseChoice.load(presetRaw: nil, phrase: "Okay computer", customPhrase: nil)
    XCTAssertEqual(custom.preset, .custom)
    XCTAssertEqual(custom.phrase, "Okay computer")
    XCTAssertEqual(custom.customPhrase, "Okay computer")
  }

  func testOfClassificationUnchangedForBuiltInStrings() {
    XCTAssertEqual(WakePhrasePreset.of(stored: "Hey Jarvis"), .jarvis)
    XCTAssertEqual(WakePhrasePreset.of(stored: "hey jarvis"), .jarvis)
    XCTAssertEqual(WakePhrasePreset.of(stored: "hey jb"), .heyJB)
    XCTAssertEqual(WakePhrasePreset.of(stored: "JB listen"), .jbListen)
    XCTAssertEqual(WakePhrasePreset.of(stored: "Okay computer"), .custom)
    XCTAssertEqual(WakePhrasePreset.of(stored: ""), .custom)
    XCTAssertEqual(WakePhrasePreset.of(stored: "  Hey Jarvis  "), .jarvis)
  }

  func testJarvisMigrationNeverClobbersExplicitCustom() {
    XCTAssertEqual(
      WakePhraseChoice.phraseAfterJarvisMigration(alreadyMigrated: false, storedPresetRaw: "custom", storedPhrase: ""),
      ""
    )
    XCTAssertEqual(
      WakePhraseChoice.phraseAfterJarvisMigration(alreadyMigrated: false, storedPresetRaw: "custom", storedPhrase: "Okay computer"),
      "Okay computer"
    )
    XCTAssertEqual(
      WakePhraseChoice.phraseAfterJarvisMigration(alreadyMigrated: false, storedPresetRaw: "custom", storedPhrase: "Hey JB"),
      "Hey JB"
    )
  }

  func testJarvisMigrationStillMovesEmptyAndOldDefault() {
    XCTAssertEqual(
      WakePhraseChoice.phraseAfterJarvisMigration(alreadyMigrated: false, storedPresetRaw: nil, storedPhrase: ""),
      "Hey Jarvis"
    )
    XCTAssertEqual(
      WakePhraseChoice.phraseAfterJarvisMigration(alreadyMigrated: false, storedPresetRaw: nil, storedPhrase: "Hey JB"),
      "Hey Jarvis"
    )
    XCTAssertEqual(
      WakePhraseChoice.phraseAfterJarvisMigration(alreadyMigrated: false, storedPresetRaw: WakePhrasePreset.heyJB.rawValue, storedPhrase: "Hey JB"),
      "Hey Jarvis"
    )
    XCTAssertEqual(
      WakePhraseChoice.phraseAfterJarvisMigration(alreadyMigrated: false, storedPresetRaw: nil, storedPhrase: "JB listen"),
      "JB listen"
    )
  }

  func testJarvisMigrationIsOneShot() {
    XCTAssertEqual(
      WakePhraseChoice.phraseAfterJarvisMigration(alreadyMigrated: true, storedPresetRaw: nil, storedPhrase: "Hey JB"),
      "Hey JB"
    )
    XCTAssertEqual(
      WakePhraseChoice.phraseAfterJarvisMigration(alreadyMigrated: true, storedPresetRaw: "custom", storedPhrase: ""),
      ""
    )
  }
}
