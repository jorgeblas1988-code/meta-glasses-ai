import XCTest
@testable import GlassesAILogic

final class PunchCommandTests: XCTestCase {
  func testStartPhrases() {
    if case .start(let title) = PunchCommandParser.classify("start punch list") { XCTAssertNil(title) }
    else { XCTFail("expected start") }
    if case .start(let title) = PunchCommandParser.classify("Hey glasses, start a punch list") { XCTAssertNil(title) }
    else { XCTFail("expected start") }
    if case .start(let title) = PunchCommandParser.classify("please begin punch list west parking lot") {
      XCTAssertEqual(title, "west parking lot")
    } else { XCTFail("expected start with title") }
  }

  func testStopAndUndoAreWholeUtterancesOnly() {
    XCTAssertEqual(PunchCommandParser.classify("stop punch list"), .stop)
    XCTAssertEqual(PunchCommandParser.classify("That's all."), .stop)
    XCTAssertEqual(PunchCommandParser.classify("undo"), .undoLast)
    XCTAssertEqual(PunchCommandParser.classify("Delete last"), .undoLast)
    XCTAssertEqual(PunchCommandParser.classify("scratch that"), .undoLast)
    // A real note that happens to contain those words is an item, not a command.
    if case .item = PunchCommandParser.classify("station 2 is leaking, don't undo the last valve") {} else { XCTFail() }
    if case .item = PunchCommandParser.classify("the pump at station 1 that's all rusted") {} else { XCTFail() }
  }

  func testSetControllerOnly() {
    if case .setController(let name) = PunchCommandParser.classify("controller B") { XCTAssertEqual(name, "B") }
    else { XCTFail("expected setController") }
    if case .setController(let name) = PunchCommandParser.classify("switch to controller C3") { XCTAssertEqual(name.uppercased(), "C3") }
    else { XCTFail("expected setController") }
    if case .item = PunchCommandParser.classify("controller A, station 12, broken head") {} else { XCTFail() }
    if case .item = PunchCommandParser.classify("controller A is leaking") {} else { XCTFail() }
  }

  func testContainsStartPhrase() {
    XCTAssertTrue(PunchCommandParser.containsStartPhrase("hey glasses start punch list"))
    XCTAssertTrue(PunchCommandParser.containsStartPhrase("start punch list"))
    XCTAssertFalse(PunchCommandParser.containsStartPhrase("broken head at station 12"))
  }
}

final class PunchFieldTests: XCTestCase {
  func testTranscriptExtraction() {
    let e = PunchFieldParser.parseTranscript("controller A, station 12, broken head")
    XCTAssertEqual(e.controller, "A")
    XCTAssertEqual(e.station, "12")
    XCTAssertEqual(e.description.lowercased(), "broken head")
  }

  func testStationVariantsAndControllerCodes() {
    let e = PunchFieldParser.parseTranscript("controller C3 station 7A leaking valve")
    XCTAssertEqual(e.controller, "C3")
    XCTAssertEqual(e.station, "7A")
    XCTAssertTrue(e.description.lowercased().contains("leaking valve"))
  }

  func testCurrentControllerContext() {
    let spoken = PunchFieldParser.parseTranscript("station 4, sprinkler stuck on")
    XCTAssertNil(spoken.controller)
    XCTAssertEqual(spoken.station, "4")
    let (resolved, current) = spoken.resolved(currentController: "B")
    XCTAssertEqual(resolved.controller, "B")
    XCTAssertEqual(current, "B")

    let switcher = PunchFieldParser.parseTranscript("controller A, station 1, cracked pipe")
    let (r2, current2) = switcher.resolved(currentController: "B")
    XCTAssertEqual(r2.controller, "A")
    XCTAssertEqual(current2, "A")
  }

  func testControllerOnlyFlag() {
    let only = PunchFieldParser.parseTranscript("controller B")
    let (resolved, _) = only.resolved(currentController: nil)
    XCTAssertTrue(resolved.isControllerOnly)
    XCTAssertEqual(resolved.controller, "B")
  }

  func testAIJSONAndFences() {
    let raw = """
    ```json
    {"controller":"A09","station":12,"description":"Broken sprinkler head"}
    ```
    """
    let e = PunchFieldParser.parseAIResponse(raw)
    XCTAssertEqual(e?.controller, "A09")
    XCTAssertEqual(e?.station, "12")
    XCTAssertEqual(e?.description, "Broken sprinkler head")
    XCTAssertNotNil(PunchFieldParser.parseAIResponse(#"{"controller_name":"C1","station_number":"3","issue":"Flooding"}"#))
    XCTAssertNil(PunchFieldParser.parseAIResponse("sorry I cannot help"))
    XCTAssertNil(PunchFieldParser.parseAIResponse(#"{"controller":"null","station":"none","description":""}"#))
  }

  func testMergedFillsGapsFromTranscript() {
    let ai = PunchExtraction(controller: nil, station: nil, description: "Broken head")
    let m = PunchFieldParser.merged(ai: ai, transcript: "controller A station 12 broken head")
    XCTAssertEqual(m.controller, "A")
    XCTAssertEqual(m.station, "12")
    XCTAssertEqual(m.description, "Broken head")
  }

  func testNullTagsStripped() {
    XCTAssertNil(PunchItem.cleanTag("null"))
    XCTAssertNil(PunchItem.cleanTag("  "))
    XCTAssertEqual(PunchItem.cleanTag("A09"), "A09")
  }
}

final class PunchStoreTests: XCTestCase {
  var dir: URL!
  var repo: PunchListRepository!

  override func setUp() {
    dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    repo = PunchListRepository(root: dir)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: dir)
  }

  func testAddUndoPersistAndExportZip() throws {
    var list = PunchList(title: "Field walk", startedAt: Date(timeIntervalSince1970: 1_704_067_200)) // 2023-12-31 16:00 UTC-8? anyway fixed
    try repo.save(list)

    let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9]) // tiny fake JPEG prefix/suffix
    var item1 = PunchItem(number: 0, controller: "A", station: "12", description: "Broken head",
                          rawTranscript: "controller A, station 12, broken head", status: .complete)
    item1 = try repo.addItem(item1, photos: [jpeg], to: &list)
    XCTAssertEqual(item1.number, 1)
    XCTAssertEqual(item1.photoFileNames, ["item-01.jpg"])
    XCTAssertEqual(list.currentController, "A")

    var item2 = PunchItem(number: 0, controller: "A", station: "7", description: "Leaking valve",
                          rawTranscript: "station 7 leaking valve", status: .pendingAI, aiError: "offline")
    item2 = try repo.addItem(item2, photos: [jpeg], to: &list)
    XCTAssertEqual(item2.number, 2)
    XCTAssertEqual(list.items.count, 2)

    let removed = try repo.removeLastItem(from: &list)
    XCTAssertEqual(removed?.number, 2)
    XCTAssertEqual(list.items.count, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: repo.photoURL(listID: list.id, fileName: "item-02.jpg").path))

    let loaded = try repo.loadAll()
    XCTAssertEqual(loaded.count, 1)
    XCTAssertEqual(loaded[0].items.count, 1)
    XCTAssertEqual(loaded[0].items[0].controller, "A")

    let csv = repo.csv(for: list)
    XCTAssertTrue(csv.contains("number,controller,station,description"))
    XCTAssertTrue(csv.contains("Broken head"))
    XCTAssertTrue(csv.contains("item-01.jpg"))
    XCTAssertEqual(PunchListRepository.csvEscape("a,b"), "\"a,b\"")
    XCTAssertEqual(PunchListRepository.csvEscape("say \"hi\""), "\"say \"\"hi\"\"\"")

    let zipURL = try repo.exportZip(list, to: dir, fileName: "export.zip")
    let zip = try Data(contentsOf: zipURL)
    XCTAssertTrue(zip.starts(with: Data([0x50, 0x4b, 0x03, 0x04])))
    // Local headers should mention the expected paths.
    let asString = String(data: zip, encoding: .isoLatin1) ?? ""
    XCTAssertTrue(asString.contains("items.csv"))
    XCTAssertTrue(asString.contains("items.json"))
    XCTAssertTrue(asString.contains("photos/item-01.jpg"))

    try repo.delete(list.id)
    XCTAssertTrue(try repo.loadAll().isEmpty)
  }

  func testDefaultTitleAndSummary() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
    let date = cal.date(from: DateComponents(timeZone: cal.timeZone, year: 2026, month: 12, day: 3, hour: 7, minute: 51))!
    let title = PunchList.defaultTitle(startedAt: date, timeZone: cal.timeZone)
    XCTAssertTrue(title.contains("Dec 3, 2026"))
    XCTAssertTrue(title.contains("7:51"))
    let item = PunchItem(number: 4, controller: "A", station: "12", description: "Broken head", rawTranscript: "x")
    XCTAssertEqual(item.summary, "A / Sta 12 — Broken head")
  }

  func testZipRoundtripWithUnzipIfAvailable() throws {
    let files = [
      ZipStore.File(path: "items.csv", data: Data("n,c\n1,A\n".utf8)),
      ZipStore.File(path: "photos/item-01.jpg", data: Data([1, 2, 3, 4])),
    ]
    let url = dir.appendingPathComponent("t.zip")
    try ZipStore.write(files, to: url)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    proc.arguments = ["-l", url.path]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe
    do {
      try proc.run()
      proc.waitUntilExit()
      if proc.terminationStatus == 0 {
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertTrue(out.contains("items.csv"))
        XCTAssertTrue(out.contains("photos/item-01.jpg"))
      }
    } catch {
      // unzip may be missing; header check above still ran in the other test
    }
  }
}

final class PunchCommandExtraTests: XCTestCase {
  func testDoneAndSiteCommands() {
    XCTAssertEqual(PunchCommandParser.classify("done"), .done)
    XCTAssertEqual(PunchCommandParser.classify("I'm done"), .done)
    XCTAssertEqual(PunchCommandParser.classify("send to JB"), .done)
    XCTAssertEqual(
      PunchCommandParser.classify(WakeWordMatcher(phrase: "Hey JB").strippingPrefix("Hey JB, I'm done")),
      .done)
    if case .setSite(let name) = PunchCommandParser.classify("site Costco Murrieta") {
      XCTAssertEqual(name.lowercased(), "costco murrieta")
    } else { XCTFail("expected setSite") }
    if case .setSite(let name) = PunchCommandParser.classify("set property Park Place") {
      XCTAssertTrue(name.lowercased().contains("park place"))
    } else { XCTFail("expected setSite") }
    if case .item = PunchCommandParser.classify("station 2 is leaking") {} else { XCTFail() }
    XCTAssertEqual(PunchCommandParser.classify("stop punch list"), .stop)
  }

  func testOldPunchListJSONStillDecodes() throws {
    let id = UUID()
    let json = """
    {"id":"\(id.uuidString)","title":"Old list","startedAt":"2026-01-01T00:00:00Z","items":[]}
    """
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    let list = try dec.decode(PunchList.self, from: Data(json.utf8))
    XCTAssertEqual(list.title, "Old list")
    XCTAssertEqual(list.uploadStatus, .local)
    XCTAssertNil(list.site)
  }
}
