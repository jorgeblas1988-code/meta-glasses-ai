import XCTest
@testable import GlassesAILogic

final class SearchTests: XCTestCase {
  private func json(_ s: String) -> Data { Data(s.utf8) }

  func testParsesPlainAnswerWithoutSearch() throws {
    let r = try ResponsesPayload.parse(json("""
    {"id":"r1","output":[{"type":"message","role":"assistant","status":"completed",
      "content":[{"type":"output_text","text":"Paris.","annotations":[]}]}],
     "usage":{"input_tokens":10,"output_tokens":3,"num_sources_used":0}}
    """))
    XCTAssertEqual(r.text, "Paris.")
    XCTAssertFalse(r.usage.usedSearch)
    XCTAssertEqual(r.usage.summary, "no search needed")
  }

  func testParsesSearchAnswerSkippingToolCallsAndReasoning() throws {
    let r = try ResponsesPayload.parse(json("""
    {"output":[
      {"type":"reasoning","summary":[]},
      {"type":"web_search_call","status":"completed","action":{"type":"search"}},
      {"type":"custom_tool_call","name":"x_keyword_search","status":"completed"},
      {"type":"message","role":"assistant","content":[
        {"type":"output_text","text":"It is 72 degrees in Murrieta.","annotations":[{"type":"url_citation","url":"https://x.ai","title":"1","start_index":0,"end_index":4}]}]}],
     "usage":{"num_sources_used":4,"server_side_tool_usage_details":{"web_search_calls":2,"x_search_calls":1,"x_posts_fetched":19}}}
    """))
    XCTAssertEqual(r.text, "It is 72 degrees in Murrieta.")
    XCTAssertEqual(r.usage.webSearchCalls, 2)
    XCTAssertEqual(r.usage.xSearchCalls, 1)
    XCTAssertEqual(r.usage.xPostsFetched, 19)
    XCTAssertEqual(r.usage.totalCalls, 3)
    XCTAssertEqual(r.usage.summary, "2 web searches, 1 X search (19 posts)")
  }

  func testCountsToolItemsWhenUsageBlockMissing() throws {
    let r = try ResponsesPayload.parse(json("""
    {"output":[{"type":"web_search_call"},{"type":"custom_tool_call","name":"x_semantic_search"},
      {"type":"message","role":"assistant","content":[{"type":"output_text","text":"Done."}]}]}
    """))
    XCTAssertEqual(r.usage.webSearchCalls, 1)
    XCTAssertEqual(r.usage.xSearchCalls, 1)
  }

  func testJoinsMultipleTextPartsAndStripsCitationsAndURLs() throws {
    let r = try ResponsesPayload.parse(json("""
    {"output":[{"type":"message","role":"assistant","content":[
      {"type":"output_text","text":"The Lakers won 112 to 104 [[1]](https://espn.com/x) last night."},
      {"type":"output_text","text":"Details at https://example.com/game."}]}]}
    """))
    XCTAssertEqual(r.text, "The Lakers won 112 to 104 last night. Details at.")
    XCTAssertFalse(r.text.contains("http"))
    XCTAssertFalse(r.text.contains("[["))
  }

  func testStripCitationsKeepsPunctuation() {
    XCTAssertEqual(ResponsesPayload.stripCitations("Sunny today [[2]](https://a.b/c)."), "Sunny today.")
    XCTAssertEqual(ResponsesPayload.stripCitations("See [1](https://a.b) now"), "See now")
  }

  func testEmptyOrMalformedThrows() {
    XCTAssertThrowsError(try ResponsesPayload.parse(Data("nope".utf8)))
    XCTAssertThrowsError(try ResponsesPayload.parse(json("{\"foo\":1}")))
    XCTAssertThrowsError(try ResponsesPayload.parse(json("{\"output\":[{\"type\":\"web_search_call\"}]}"))) { e in
      XCTAssertEqual(e as? ChatPayloadError, .emptyAnswer)
    }
  }

  func testRequestBodyShape() throws {
    let tools = SearchTools.tools(timeZoneID: "America/Los_Angeles", countryCode: "us", now: Date(timeIntervalSince1970: 1_796_000_000))
    let data = try ResponsesPayload.requestBody(
      model: "grok-4.7", systemPrompt: "sys", history: [ChatTurn(role: "user", text: "hi"), ChatTurn(role: "assistant", text: "hello")],
      question: "q", imageJPEG: nil, imageDetail: "auto", reasoningEffort: "low", tools: tools)
    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(obj["model"] as? String, "grok-4.7")
    XCTAssertEqual(obj["max_turns"] as? Int, SearchTools.maxTurns)
    XCTAssertEqual(obj["store"] as? Bool, false)
    XCTAssertEqual(obj["include"] as? [String], ["no_inline_citations"])
    XCTAssertEqual((obj["reasoning"] as? [String: Any])?["effort"] as? String, "low")
    let input = try XCTUnwrap(obj["input"] as? [[String: Any]])
    XCTAssertEqual(input.map { $0["role"] as? String }, ["system", "user", "assistant", "user"])
    let t = try XCTUnwrap(obj["tools"] as? [[String: Any]])
    XCTAssertEqual(t.map { $0["type"] as? String }, ["web_search", "x_search"])
    let loc = try XCTUnwrap(t[0]["user_location"] as? [String: Any])
    XCTAssertEqual(loc["timezone"] as? String, "America/Los_Angeles")
    XCTAssertEqual(loc["country"] as? String, "US")
    XCTAssertNotNil(t[1]["from_date"])
  }

  func testRequestBodyImageUsesInputImage() throws {
    let data = try ResponsesPayload.requestBody(
      model: "m", systemPrompt: "", history: [], question: "what is this", imageJPEG: Data([0xFF, 0xD8]), imageDetail: "low",
      reasoningEffort: nil, tools: [["type": "web_search"]])
    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let input = try XCTUnwrap(obj["input"] as? [[String: Any]])
    let parts = try XCTUnwrap(input.last?["content"] as? [[String: Any]])
    XCTAssertEqual(parts[0]["type"] as? String, "input_text")
    XCTAssertEqual(parts[1]["type"] as? String, "input_image")
    XCTAssertTrue((parts[1]["image_url"] as? String ?? "").hasPrefix("data:image/jpeg;base64,"))
    XCTAssertEqual(parts[1]["detail"] as? String, "low")
    XCTAssertNil(obj["reasoning"])
  }

  func testFallbackRules() {
    XCTAssertTrue(ResponsesPayload.shouldFallBackToChat(status: 400, message: "images not supported with tools"))
    XCTAssertTrue(ResponsesPayload.shouldFallBackToChat(status: 422, message: "bad"))
    XCTAssertTrue(ResponsesPayload.shouldFallBackToChat(status: 410, message: "gone"))
    XCTAssertFalse(ResponsesPayload.shouldFallBackToChat(status: 401, message: "bad key"))
    XCTAssertFalse(ResponsesPayload.shouldFallBackToChat(status: 400, message: "Incorrect API key provided"))
    XCTAssertFalse(ResponsesPayload.shouldFallBackToChat(status: 429, message: "rate"))
    XCTAssertFalse(ResponsesPayload.shouldFallBackToChat(status: 500, message: "oops"))
  }

  func testPromptDirectives() {
    let p = SearchPrompt.adding(to: "Be brief.")
    XCTAssertTrue(p.hasPrefix("Be brief."))
    XCTAssertTrue(p.contains("no URLs"))
    XCTAssertEqual(SearchPrompt.adding(to: ""), SearchPrompt.directive)
  }

  func testDailyBudget() {
    var b = SearchBudget(day: "2026-12-04")
    XCTAssertTrue(b.allowsSearch(on: "2026-12-04"))
    b = b.recording(SearchUsage(webSearchCalls: 30, xSearchCalls: 20, xPostsFetched: 150), on: "2026-12-04")
    XCTAssertEqual(b.calls, 50)
    XCTAssertFalse(b.allowsSearch(on: "2026-12-04"))
    XCTAssertTrue(b.allowsSearch(on: "2026-12-05"), "a new day resets the counts")
    let x = SearchBudget(day: "d").recording(SearchUsage(webSearchCalls: 1, xSearchCalls: 1, xPostsFetched: 200), on: "d")
    XCTAssertFalse(x.allowsSearch(on: "d"), "X post cap")
    XCTAssertEqual(SearchBudget(day: "old", calls: 49).rolled(to: "new").calls, 0)
  }
}
