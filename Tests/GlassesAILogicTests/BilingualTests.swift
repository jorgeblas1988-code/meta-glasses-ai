import XCTest
@testable import GlassesAILogic

final class SpanishWakeWordTests: XCTestCase {
  let m = WakeWordMatcher(phrase: "Hey JB")

  func testSpanishMisTranscriptions() {
    XCTAssertEqual(m.lastMatch(in: "ey jota be qué hora es")?.remainder, "qué hora es")
    XCTAssertEqual(m.lastMatch(in: "oye JB qué es eso")?.remainder, "qué es eso")
    XCTAssertEqual(m.lastMatch(in: "hey yei bi agregar problema")?.remainder, "agregar problema")
    XCTAssertEqual(m.lastMatch(in: "Oye, JB, listo")?.remainder, "listo")
    XCTAssertEqual(m.lastMatch(in: "bueno oye jb dile a jb que venga")?.remainder, "dile a jb que venga")
    XCTAssertEqual(m.lastMatch(in: "ey jota be")?.remainder, "")
  }
  func testEnglishStillWorks() {
    XCTAssertEqual(m.lastMatch(in: "hey jay bee add issue")?.remainder, "add issue")
    XCTAssertNil(m.lastMatch(in: "oye mira ese trabajo"))
    XCTAssertNil(m.lastMatch(in: "to be or not to be"))
    XCTAssertNil(m.lastMatch(in: "a job at the store"))
  }
}

final class SpanishCommandTests: XCTestCase {
  func testAddIssueFillersAreStripped() {
    XCTAssertEqual(PunchCommandParser.classify("agregar problema controlador A estación 5 fuga"),
                   .item("controlador A estación 5 fuga"))
    XCTAssertEqual(PunchCommandParser.classify("Añadir problema cabeza rota"), .item("cabeza rota"))
    XCTAssertEqual(PunchCommandParser.classify("anadir problema cabeza rota"), .item("cabeza rota"))
    XCTAssertEqual(PunchCommandParser.classify("nuevo problema, válvula con fuga"), .item("válvula con fuga"))
  }
  func testDone() {
    for p in ["listo", "Listo.", "terminado", "ya terminé", "Ya termine", "he terminado"] {
      XCTAssertEqual(PunchCommandParser.classify(p), .done, p)
    }
  }
  func testCancelEndsTheList() {
    XCTAssertEqual(PunchCommandParser.classify("cancelar"), .stop)
    XCTAssertEqual(PunchCommandParser.classify("Cancelar."), .stop)
  }
  func testUndo() {
    for p in ["deshacer", "Deshacer", "borrar el último", "borrar el ultimo", "borra el último"] {
      XCTAssertEqual(PunchCommandParser.classify(p), .undoLast, p)
    }
  }
  func testStartAndSpanishSite() {
    XCTAssertEqual(PunchCommandParser.classify("empezar punch list Costco Murrieta"), .start(title: "costco murrieta"))
    XCTAssertEqual(PunchCommandParser.classify("sitio Costco Murrieta"), .setSite("Costco Murrieta"))
  }
  func testSpanishController() {
    XCTAssertEqual(PunchCommandParser.classify("controlador B"), .setController("B"))
    if case .item = PunchCommandParser.classify("controlador A con fuga") {} else { XCTFail("leaking controller note is an item") }
  }
  func testEnglishUnchanged() {
    XCTAssertEqual(PunchCommandParser.classify("done"), .done)
    XCTAssertEqual(PunchCommandParser.classify("undo"), .undoLast)
    XCTAssertEqual(PunchCommandParser.classify("add issue station 3 leaking"), .item("station 3 leaking"))
  }
  func testSpanishFieldExtraction() {
    let e = PunchFieldParser.parseTranscript("controlador A estación 12 cabeza rota")
    XCTAssertEqual(e.controller, "A")
    XCTAssertEqual(e.station, "12")
    XCTAssertEqual(e.description, "cabeza rota")
    let e2 = PunchFieldParser.parseTranscript("controlador Park Place B4 y estacion 7 fuga")
    XCTAssertEqual(e2.controller, "Park Place B4")
    XCTAssertEqual(e2.station, "7")
  }
  func testPromptAsksForEnglishDescription() {
    XCTAssertTrue(PunchFieldParser.systemPrompt.contains("ALWAYS write the description in clear, professional English"))
  }
}

final class SpanishTellJBTests: XCTestCase {
  func testTellPrefixes() {
    XCTAssertEqual(AssistantIntent.tellJBText(from: "dile a JB que pida más cabezas"), "que pida más cabezas")
    XCTAssertEqual(AssistantIntent.tellJBText(from: "Pregúntale a JB, ¿qué hacemos?"), "¿qué hacemos?")
    XCTAssertEqual(AssistantIntent.tellJBText(from: "preguntale a jb si ya llego"), "si ya llego")
    XCTAssertEqual(AssistantIntent.tellJBText(from: "manda a JB"), "")
    XCTAssertEqual(AssistantIntent.tellJBText(from: "Mándale a JB la foto"), "la foto")
    XCTAssertNil(AssistantIntent.tellJBText(from: "qué estoy viendo"))
    XCTAssertEqual(AssistantIntent.tellJBText(from: "tell JB to order more heads"), "to order more heads")
  }
  func testNonTrivialSpanishActions() {
    XCTAssertTrue(AssistantIntent.isNonTrivial("manda un correo al gerente del sitio"))
    XCTAssertTrue(AssistantIntent.isNonTrivial("recuérdame llamar a Craig mañana"))
    XCTAssertTrue(AssistantIntent.isNonTrivial("envía el reporte"))
    XCTAssertTrue(AssistantIntent.isNonTrivial("dile a JB que necesitamos una válvula"))
    XCTAssertFalse(AssistantIntent.isNonTrivial("qué estoy viendo"))
    XCTAssertFalse(AssistantIntent.isNonTrivial("qué es eso"))
    XCTAssertFalse(AssistantIntent.isNonTrivial("qué hora es en Oaxaca"))
  }
  func testFoldIsLocaleNeutral() {
    XCTAssertEqual(AssistantIntent.fold("ÑANDÚ  Añadir"), "nandu anadir")
    XCTAssertEqual(PunchCommandParser.normalize("Ya terminé!"), "ya termine")
  }
}

final class TranscriptPickerTests: XCTestCase {
  // A stand-in for NLLanguageRecognizer: looks at a few words.
  func detect(_ t: String) -> String? { LanguageGuess.detect(t) }

  func testLanguageAgreementBeatsConfidence() {
    // The English recognizer turns Spanish speech into nonsense that no language check accepts as English.
    let en = TranscriptCandidate(localeID: "en-US", text: "kay oar ah ace wah haka", confidence: 0.9)
    let es = TranscriptCandidate(localeID: "es-MX", text: "qué hora es en Oaxaca", confidence: 0.4)
    XCTAssertEqual(TranscriptPicker.pick([en, es], detectLanguage: detect)?.localeID, "es-MX")
    XCTAssertEqual(TranscriptPicker.pick([es, en], detectLanguage: detect)?.localeID, "es-MX")
  }
  func testEnglishSpeechPicksEnglish() {
    let en = TranscriptCandidate(localeID: "en-US", text: "what time is it in Oaxaca", confidence: 0.3)
    let es = TranscriptCandidate(localeID: "es-MX", text: "guat taim is it en oaxaca", confidence: 0.8)
    XCTAssertEqual(TranscriptPicker.pick([en, es], detectLanguage: detect)?.localeID, "en-US")
  }
  func testBothAgreeThenHigherConfidence() {
    let a = TranscriptCandidate(localeID: "en-US", text: "what is that", confidence: 0.5)
    let b = TranscriptCandidate(localeID: "es-MX", text: "qué es eso", confidence: 0.9)
    // Detector claims both are right for their own recogniser.
    XCTAssertEqual(TranscriptPicker.pick([a, b], detectLanguage: { $0.hasPrefix("qu") ? "es" : "en" })?.localeID, "es-MX")
  }
  func testNeitherAgreesThenConfidence() {
    let a = TranscriptCandidate(localeID: "en-US", text: "xx yy", confidence: 0.7)
    let b = TranscriptCandidate(localeID: "es-MX", text: "zz ww", confidence: 0.2)
    XCTAssertEqual(TranscriptPicker.pick([b, a], detectLanguage: { _ in nil })?.localeID, "en-US")
  }
  func testTieThenLonger() {
    let a = TranscriptCandidate(localeID: "en-US", text: "hello there", confidence: 0.5)
    let b = TranscriptCandidate(localeID: "es-MX", text: "hello there friend", confidence: 0.5)
    XCTAssertEqual(TranscriptPicker.pick([a, b], detectLanguage: { _ in nil })?.localeID, "es-MX")
    XCTAssertEqual(TranscriptPicker.pick([b, a], detectLanguage: { _ in nil })?.localeID, "es-MX")
  }
  func testEmptyIsIgnoredAndSingleWins() {
    let a = TranscriptCandidate(localeID: "en-US", text: "  ", confidence: 0.99)
    let b = TranscriptCandidate(localeID: "es-MX", text: "listo", confidence: 0.1)
    XCTAssertEqual(TranscriptPicker.pick([a, b], detectLanguage: { _ in nil })?.text, "listo")
    XCTAssertNil(TranscriptPicker.pick([a], detectLanguage: { _ in nil }))
    XCTAssertNil(TranscriptPicker.pick([], detectLanguage: { _ in nil }))
  }
}

final class LanguageSupportTests: XCTestCase {
  func testListeningOptions() {
    XCTAssertEqual(ListeningLanguage.options.first?.id, "en+es")
    XCTAssertEqual(ListeningLanguage.options.first?.label, "English + Spanish")
    XCTAssertTrue(ListeningLanguage.options.map(\.id).contains("en-US"))
    XCTAssertTrue(ListeningLanguage.options.map(\.id).contains("es-MX"))
    XCTAssertEqual(ListeningLanguage.localeIDs(for: "en+es"), ["en-US", "es-MX"])
    XCTAssertEqual(ListeningLanguage.localeIDs(for: "fr-FR"), ["fr-FR"])
    XCTAssertEqual(ListeningLanguage.languageCode(of: "es-MX"), "es")
    XCTAssertEqual(ListeningLanguage.languageCode(of: "zh-Hans"), "zh")
  }
  func testFallbackNotice() {
    let n = ListeningLanguage.fallbackNotice(dropped: "es-MX", kept: "en-US")
    XCTAssertTrue(n.contains("Spanish"))
    XCTAssertTrue(n.contains("English only"))
  }
  func testLanguageGuess() {
    XCTAssertEqual(LanguageGuess.detect("¿Qué hora es en Oaxaca?"), "es")
    XCTAssertEqual(LanguageGuess.detect("What time is it in Oaxaca"), "en")
    XCTAssertEqual(LanguageGuess.detect("agregar problema controlador A"), "es")
    XCTAssertNil(LanguageGuess.detect("JB"))
  }
  func testGrokTTSLanguageCodes() {
    XCTAssertEqual(ReplyLanguage.grokCode(forLanguage: "en", preferredLocaleID: "en-US"), "en")
    XCTAssertEqual(ReplyLanguage.grokCode(forLanguage: "es", preferredLocaleID: "en+es"), "es-MX")
    XCTAssertEqual(ReplyLanguage.grokCode(forLanguage: "es", preferredLocaleID: "es-ES"), "es-ES")
    XCTAssertEqual(ReplyLanguage.grokCode(forLanguage: "pt", preferredLocaleID: "pt-BR"), "pt-BR")
    XCTAssertEqual(ReplyLanguage.grokCode(forLanguage: "fr"), "fr")
    XCTAssertEqual(ReplyLanguage.grokCode(forLanguage: "nl"), "auto")
  }
  func testIPhoneVoiceLocales() {
    XCTAssertEqual(ReplyLanguage.speechLocaleID(forLanguage: "es", preferredLocaleID: "en+es"), "es-MX")
    XCTAssertEqual(ReplyLanguage.speechLocaleID(forLanguage: "en", preferredLocaleID: "en+es"), "en-US")
    XCTAssertEqual(ReplyLanguage.speechLocaleID(forLanguage: "en", preferredLocaleID: "en-GB"), "en-GB")
    XCTAssertEqual(ReplyLanguage.speechLocaleID(forLanguage: "es", preferredLocaleID: "en-GB"), "es-MX")
  }
  func testSystemPromptDirective() {
    let p = LanguagePrompt.withDirective("You are a helper.")
    XCTAssertTrue(p.contains("same language the user spoke"))
    XCTAssertEqual(LanguagePrompt.withDirective(p), p)           // not added twice
    XCTAssertEqual(LanguagePrompt.withDirective(""), LanguagePrompt.directive)
  }
  func testRemoteListKeepsRawTranscriptAndEnglishDescription() throws {
    var list = PunchList(title: "t", startedAt: Date(timeIntervalSince1970: 0))
    list.items = [PunchItem(number: 1, controller: "A", station: "12", description: "Broken sprinkler head",
                            rawTranscript: "controlador A estación 12 cabeza rota", status: .complete)]
    let csv = PunchListRepository(root: FileManager.default.temporaryDirectory).csv(for: list)
    XCTAssertTrue(csv.contains("Broken sprinkler head"))
    XCTAssertTrue(csv.contains("controlador A estación 12 cabeza rota"))
  }
}
