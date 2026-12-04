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
  func testHeyJBSpokenLetters() {
    let m = WakeWordMatcher(phrase: "Hey JB")
    XCTAssertEqual(m.lastMatch(in: "Hey JB, what am I looking at?")?.remainder, "what am I looking at?")
    XCTAssertEqual(m.lastMatch(in: "hey jay bee add issue station 3 leaking")?.remainder, "add issue station 3 leaking")
    XCTAssertEqual(m.lastMatch(in: "hey JV what's that")?.remainder, "what's that")
    XCTAssertEqual(m.lastMatch(in: "a JB stop punch list")?.remainder, "stop punch list")
    XCTAssertEqual(m.lastMatch(in: "hey jb")?.remainder, "")
    XCTAssertEqual(m.lastMatch(in: "Hey J B, undo")?.remainder, "undo")
  }
  func testHeyJBDoesNotMatchAJob() {
    XCTAssertNil(WakeWordMatcher(phrase: "Hey JB").lastMatch(in: "a job at the store"))
    XCTAssertNil(WakeWordMatcher(phrase: "Hey JB").lastMatch(in: "the weather is nice today"))
  }
  func testStrippingPrefix() {
    let m = WakeWordMatcher(phrase: "Hey JB")
    XCTAssertEqual(m.strippingPrefix("Hey jay bee, add issue leaking"), "add issue leaking")
    XCTAssertEqual(m.strippingPrefix("just a typed note"), "just a typed note")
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

final class JBLinkTests: XCTestCase {
  func testJBLinkPayloadParse() throws {
    let json = """
    {"v":1,"webhookURL":"https://example.com/hook","webhookSecret":"s3cret-value","githubToken":"ghp_abcdefghij","repo":"jorgeblas1988-code/glasses-ai-inbox"}
    """
    let p = try JBLinkPayload.parse(json)
    XCTAssertEqual(p.webhookURL, "https://example.com/hook")
    XCTAssertEqual(p.owner, "jorgeblas1988-code")
    XCTAssertEqual(p.repoName, "glasses-ai-inbox")
    XCTAssertTrue(p.webhookReady)
    XCTAssertTrue(p.githubReady)
    XCTAssertTrue(p.maskedSecret().hasPrefix("••••"))
    XCTAssertFalse(p.maskedSecret().contains("s3cret-value"))
    XCTAssertFalse(p.maskedToken().contains("ghp_abcdefghij"))
  }

  func testJBLinkPayloadRejectsGarbage() {
    XCTAssertThrowsError(try JBLinkPayload.parse("not json"))
    XCTAssertThrowsError(try JBLinkPayload.parse("{}"))
  }

  func testTellJBIntent() {
    XCTAssertEqual(AssistantIntent.tellJBText(from: "tell JB to order more heads"), "to order more heads")
    XCTAssertEqual(AssistantIntent.tellJBText(from: "Ask JB, what's the plan?"), "what's the plan?")
    XCTAssertEqual(AssistantIntent.tellJBText(from: "send to jb"), "")
    XCTAssertNil(AssistantIntent.tellJBText(from: "what am I looking at?"))
  }

  func testNonTrivialSplit() {
    XCTAssertFalse(AssistantIntent.isNonTrivial("what am I looking at?"))
    XCTAssertFalse(AssistantIntent.isNonTrivial("what's that"))
    XCTAssertTrue(AssistantIntent.isNonTrivial("please email the site manager about the leak at station 12"))
    XCTAssertTrue(AssistantIntent.isNonTrivial("tell JB we need a valve"))
  }

  func testReplyParseSingleAndArray() throws {
    let id = UUID()
    let one = try JSONSerialization.data(withJSONObject: ["requestId": id.uuidString, "text": "On it."])
    XCTAssertEqual(JBReply.parse(one).first?.text, "On it.")
    XCTAssertEqual(JBReply.parse(one).first?.requestId, id)
    let many = try JSONSerialization.data(withJSONObject: [
      "replies": [
        ["requestId": id.uuidString, "text": "First"],
        ["request_id": UUID().uuidString, "message": "Second"],
      ]
    ])
    XCTAssertEqual(JBReply.parse(many).count, 2)
    XCTAssertEqual(JBReply.parse(Data("{}".utf8)), [])
  }

  func testSiteSlug() {
    XCTAssertEqual(PunchList.siteSlug("Costco Murrieta"), "costco-murrieta")
    XCTAssertEqual(PunchList.siteSlug(nil), "untitled")
    XCTAssertEqual(PunchList.siteSlug("  "), "untitled")
  }

  func testJBLinkMergeKeepsExistingSecret() throws {
    let existing = JBLinkPayload(
      webhookURL: "https://old.example/hook",
      webhookSecret: "pasted-secret",
      githubToken: "old-token",
      repo: "old/repo"
    )
    let imported = try JBLinkPayload.parse("""
    {"v":1,"webhookURL":"https://new.example/hook","webhookSecret":"","githubToken":"new-token","repo":"jorgeblas1988-code/glasses-ai-inbox"}
    """)
    let merged = imported.merging(over: existing)
    XCTAssertEqual(merged.webhookURL, "https://new.example/hook")
    XCTAssertEqual(merged.webhookSecret, "pasted-secret")
    XCTAssertEqual(merged.githubToken, "new-token")
    XCTAssertEqual(merged.repo, "jorgeblas1988-code/glasses-ai-inbox")
    XCTAssertTrue(merged.webhookReady)
    XCTAssertEqual(merged.webhookStatus, "Webhook ready")
    XCTAssertEqual(merged.githubStatus, "GitHub ready")
  }

  func testJBLinkMergeEmptyImportKeepsAllExisting() throws {
    let existing = JBLinkPayload(
      webhookURL: "https://keep.example/hook",
      webhookSecret: "keep-secret",
      githubToken: "keep-token",
      repo: "keep/repo"
    )
    let imported = try JBLinkPayload.parse("""
    {"v":1,"webhookURL":"https://keep.example/hook","webhookSecret":"","githubToken":"","repo":""}
    """)
    let merged = imported.merging(over: existing)
    XCTAssertEqual(merged.webhookSecret, "keep-secret")
    XCTAssertEqual(merged.githubToken, "keep-token")
    XCTAssertEqual(merged.repo, "keep/repo")
  }

  func testJBLinkStatusMissingSecret() {
    let p = JBLinkPayload(
      webhookURL: "https://example.com/hook",
      webhookSecret: "",
      githubToken: "",
      repo: ""
    )
    XCTAssertEqual(p.webhookStatus, "Webhook missing secret")
    XCTAssertEqual(p.githubStatus, "GitHub missing")
    XCTAssertFalse(p.webhookReady)
  }
}
