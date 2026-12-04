import XCTest
@testable import GlassesAILogic

final class WakeWordTests: XCTestCase {
  func testBasicMatchAndRemainder() {
    let m = WakeWordMatcher(phrase: "hey glasses")
    XCTAssertEqual(m.lastMatch(in: "Hey glasses, what am I looking at?")?.remainder, "what am I looking at?")
  }
  func testNoMatch() {
    XCTAssertNil(WakeWordMatcher(phrase: "hey glasses").lastMatch(in: "the weather is nice today"))
  }
  func testWakeOnlyHasEmptyRemainder() {
    XCTAssertEqual(WakeWordMatcher(phrase: "hey glasses").lastMatch(in: "hey glasses")?.remainder, "")
  }
  func testMergedWords() {
    XCTAssertEqual(WakeWordMatcher(phrase: "hey glasses").lastMatch(in: "heyglasses read this")?.remainder, "read this")
  }
  func testFuzzyAndHay() {
    let m = WakeWordMatcher(phrase: "hey jarvis")
    XCTAssertEqual(m.lastMatch(in: "hay jarvus what time is it")?.remainder, "what time is it")
  }
  func testSingleWordPhrase() {
    XCTAssertEqual(WakeWordMatcher(phrase: "Jarvis").lastMatch(in: "ok jarvis tell me a joke")?.remainder, "tell me a joke")
  }
  func testLastOccurrenceWins() {
    let m = WakeWordMatcher(phrase: "hey glasses")
    XCTAssertEqual(m.lastMatch(in: "hey glasses um hey glasses what is that")?.remainder, "what is that")
  }
  func testShortWordsNeedExactMatch() {
    XCTAssertNil(WakeWordMatcher(phrase: "ok go").lastMatch(in: "ok no thanks"))
  }
  func testEmptyPhraseNeverMatches() {
    XCTAssertNil(WakeWordMatcher(phrase: "  ").lastMatch(in: "anything"))
  }
}

final class ChatPayloadTests: XCTestCase {
  func testBodyWithImage() throws {
    let data = try ChatPayload.requestBody(
      model: "m", systemPrompt: "sys", history: [ChatTurn(role: "user", text: "a"), ChatTurn(role: "assistant", text: "b")],
      question: "q", imageJPEG: Data([1, 2, 3]), imageDetail: "auto", reasoningEffort: "low")
    let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    XCTAssertEqual(obj["model"] as? String, "m")
    XCTAssertEqual(obj["reasoning_effort"] as? String, "low")
    let msgs = obj["messages"] as! [[String: Any]]
    XCTAssertEqual(msgs.count, 4)
    XCTAssertEqual(msgs[0]["role"] as? String, "system")
    let parts = msgs[3]["content"] as! [[String: Any]]
    XCTAssertEqual(parts[0]["type"] as? String, "text")
    let img = parts[1]["image_url"] as! [String: Any]
    XCTAssertEqual(img["url"] as? String, "data:image/jpeg;base64,AQID")
    XCTAssertEqual(img["detail"] as? String, "auto")
  }
  func testBodyTextOnlyOmitsEmptyOptionals() throws {
    let data = try ChatPayload.requestBody(model: "m", systemPrompt: "", history: [], question: "q",
                                           imageJPEG: nil, imageDetail: "auto", reasoningEffort: "")
    let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    XCTAssertNil(obj["reasoning_effort"])
    let msgs = obj["messages"] as! [[String: Any]]
    XCTAssertEqual(msgs.count, 1)
    XCTAssertEqual(msgs[0]["content"] as? String, "q")
  }
  func testParseAnswer() throws {
    let json = #"{"choices":[{"message":{"role":"assistant","content":"  Hello there  "}}]}"#
    XCTAssertEqual(try ChatPayload.parseAnswer(from: Data(json.utf8)), "Hello there")
  }
  func testParseAnswerParts() throws {
    let json = #"{"choices":[{"message":{"content":[{"type":"text","text":"A"},{"type":"text","text":"B"}]}}]}"#
    XCTAssertEqual(try ChatPayload.parseAnswer(from: Data(json.utf8)), "A B")
  }
  func testParseErrors() {
    XCTAssertThrowsError(try ChatPayload.parseAnswer(from: Data("{}".utf8)))
    XCTAssertEqual(ChatPayload.parseErrorMessage(from: Data(#"{"error":{"message":"bad key"}}"#.utf8)), "bad key")
  }
}

final class TextTests: XCTestCase {
  func testSpeechCleaning() {
    let s = TextCleaner.forSpeech("# Title\n**Bold** and [a link](https://x.com) see https://y.com\n- item one\n- item two")
    XCTAssertFalse(s.contains("*")); XCTAssertFalse(s.contains("http")); XCTAssertFalse(s.contains("#"))
    XCTAssertTrue(s.contains("Bold and a link"))
  }
  func testHistoryExpiryAndCap() {
    var h = ConversationHistory(maxTurns: 4, expiry: 60)
    let t0 = Date(timeIntervalSince1970: 0)
    h.add(question: "1", answer: "a", now: t0)
    h.add(question: "2", answer: "b", now: t0)
    h.add(question: "3", answer: "c", now: t0)
    XCTAssertEqual(h.recent(now: t0).count, 4)
    XCTAssertEqual(h.recent(now: t0.addingTimeInterval(61)).count, 0)
  }

  func testTTSChunksShortTextStaysOne() {
    XCTAssertEqual(TextCleaner.chunksForTTS("Hello there."), ["Hello there."])
  }

  func testTTSChunksEmpty() {
    XCTAssertEqual(TextCleaner.chunksForTTS("   "), [])
  }

  func testTTSChunksSplitsOnSentences() {
    let a = String(repeating: "A", count: 40) + "."
    let b = String(repeating: "B", count: 40) + "."
    let c = String(repeating: "C", count: 20) + "."
    let chunks = TextCleaner.chunksForTTS(a + " " + b + " " + c, maxChunk: 50, hardCap: 1000)
    XCTAssertEqual(chunks, [a, b, c])
  }

  func testTTSHardCapTrimsAtSentence() {
    let first = String(repeating: "A", count: 20) + "."
    let second = String(repeating: "B", count: 40) + "."
    let chunks = TextCleaner.chunksForTTS(first + " " + second, maxChunk: 100, hardCap: 30)
    XCTAssertEqual(chunks, [first])
  }
}
