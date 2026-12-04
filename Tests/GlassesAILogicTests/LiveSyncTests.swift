import XCTest
@testable import GlassesAILogic

final class LiveSyncTests: XCTestCase {
  private func item(_ n: Int, _ desc: String = "leak", photo: Bool = true, id: UUID = UUID()) -> PunchItem {
    PunchItem(id: id, number: n, controller: "A", station: "\(n)", description: desc, rawTranscript: desc,
              photoFileNames: photo ? ["p\(n).jpg"] : [])
  }
  private func list(_ items: [PunchItem], site: String? = "Costco") -> PunchList {
    PunchList(title: "t", items: items, site: site)
  }

  func testFirstBatchEverythingIsNew() {
    let l = list([item(1), item(2, photo: false)])
    let plan = LiveBatchPlanner.plan(for: l)
    XCTAssertEqual(plan.newItemIDs, l.items.map(\.id))
    XCTAssertTrue(plan.changedItemIDs.isEmpty)
    XCTAssertEqual(plan.photoUploads.map(\.remoteName), ["item-1.jpg"])
    XCTAssertTrue(plan.needsWebhook)
    XCTAssertTrue(plan.needsUpload)
  }

  func testNothingChangedMeansNoBatch() {
    var l = list([item(1), item(2)])
    var state = LiveSyncState(folder: "f")
    state = LiveBatchPlanner.markingPhotos(LiveBatchPlanner.plan(for: l).photoUploads, in: state)
    state = LiveBatchPlanner.markingSynced(l, in: state)
    l.liveSync = state
    let plan = LiveBatchPlanner.plan(for: l)
    XCTAssertTrue(plan.isEmpty)
    XCTAssertFalse(plan.needsWebhook)
    XCTAssertTrue(plan.photoUploads.isEmpty)
  }

  func testOnlyNewItemsAndNewPhotosAfterAFirstBatch() {
    var l = list([item(1)])
    var state = LiveSyncState(folder: "f")
    state = LiveBatchPlanner.markingPhotos(LiveBatchPlanner.plan(for: l).photoUploads, in: state)
    state = LiveBatchPlanner.markingSynced(l, in: state)
    l.liveSync = state
    let second = item(2)
    l.items.append(second)
    let plan = LiveBatchPlanner.plan(for: l)
    XCTAssertEqual(plan.newItemIDs, [second.id])
    XCTAssertEqual(plan.photoUploads.map(\.remoteName), ["item-2.jpg"], "item 1's photo is not re-uploaded")
    XCTAssertEqual(plan.notifyItemIDs, [second.id])
  }

  func testChangedItemIsDetected() {
    var l = list([item(1, "broken head")])
    var state = LiveBatchPlanner.markingSynced(l, in: LiveSyncState(folder: "f"))
    state = LiveBatchPlanner.markingPhotos(LiveBatchPlanner.plan(for: l).photoUploads, in: state)
    l.liveSync = state
    l.items[0].description = "broken rotor head, needs replacing"
    let plan = LiveBatchPlanner.plan(for: l)
    XCTAssertEqual(plan.changedItemIDs, [l.items[0].id])
    XCTAssertTrue(plan.newItemIDs.isEmpty)
    XCTAssertTrue(plan.photoUploads.isEmpty, "same photo, nothing to upload")
    XCTAssertTrue(plan.needsWebhook)
  }

  func testPendingAIFilledInCountsAsChanged() {
    var it = item(1, "raw words")
    it.status = .pendingAI
    var l = list([it])
    l.liveSync = LiveBatchPlanner.markingPhotos(LiveBatchPlanner.plan(for: l).photoUploads, in: LiveBatchPlanner.markingSynced(l, in: LiveSyncState(folder: "f")))
    l.items[0].status = .complete
    XCTAssertEqual(LiveBatchPlanner.plan(for: l).changedItemIDs.count, 1)
  }

  func testRemovalAloneUploadsQuietlyWithoutWebhook() {
    var l = list([item(1), item(2)])
    l.liveSync = LiveBatchPlanner.markingPhotos(LiveBatchPlanner.plan(for: l).photoUploads, in: LiveBatchPlanner.markingSynced(l, in: LiveSyncState(folder: "f")))
    let removed = l.items.removeLast()
    let plan = LiveBatchPlanner.plan(for: l)
    XCTAssertEqual(plan.removedItemIDs, [removed.id.uuidString])
    XCTAssertTrue(plan.needsUpload)
    XCTAssertFalse(plan.needsWebhook)
  }

  func testReusedItemNumberAfterUndoUploadsThePhotoAgain() {
    var l = list([item(1), item(2)])
    l.liveSync = LiveBatchPlanner.markingPhotos(LiveBatchPlanner.plan(for: l).photoUploads, in: LiveBatchPlanner.markingSynced(l, in: LiveSyncState(folder: "f")))
    l.items.removeLast()
    let replacement = item(2, "different")      // new id, same number → same remote file name
    l.items.append(replacement)
    let plan = LiveBatchPlanner.plan(for: l)
    XCTAssertEqual(plan.newItemIDs, [replacement.id])
    XCTAssertEqual(plan.photoUploads.map(\.itemID), [replacement.id])
  }

  func testSiteChangeAloneIsAQuietUpload() {
    var l = list([item(1)], site: nil)
    l.liveSync = LiveBatchPlanner.markingPhotos(LiveBatchPlanner.plan(for: l).photoUploads, in: LiveBatchPlanner.markingSynced(l, in: LiveSyncState(folder: "f")))
    l.site = "Nissho HQ"
    let plan = LiveBatchPlanner.plan(for: l)
    XCTAssertTrue(plan.siteChanged)
    XCTAssertTrue(plan.needsUpload)
    XCTAssertFalse(plan.needsWebhook)
  }

  func testPhotosRememberedEvenIfWebhookFailed() {
    let l = list([item(1), item(2)])
    let plan = LiveBatchPlanner.plan(for: l)
    // Photos went up, then the webhook failed: only photos are recorded, items stay "unsent".
    let state = LiveBatchPlanner.markingPhotos(plan.photoUploads, in: LiveSyncState(folder: "f"))
    var retry = l
    retry.liveSync = state
    let again = LiveBatchPlanner.plan(for: retry)
    XCTAssertEqual(again.newItemIDs.count, 2, "JB still hasn't been told")
    XCTAssertTrue(again.photoUploads.isEmpty, "photos are not uploaded twice")
  }

  func testIntervalPolicy() {
    let now = Date()
    XCTAssertTrue(LiveSyncPolicy.isDue(now: now, lastRun: nil))
    XCTAssertFalse(LiveSyncPolicy.isDue(now: now, lastRun: now.addingTimeInterval(-60)))
    XCTAssertTrue(LiveSyncPolicy.isDue(now: now, lastRun: now.addingTimeInterval(-91)))
    XCTAssertEqual(LiveSyncPolicy.interval, 90)
  }

  func testWebhookBody() {
    let l = list([item(1), item(2)])
    let plan = LiveBatchPlanner.plan(for: l)
    let rid = UUID()
    let body = LiveBatchPlanner.webhookBody(requestID: rid, path: "punchlists/x", plan: plan, site: "Costco", itemCount: 2)
    XCTAssertEqual(body["type"] as? String, "punchlist_items")
    XCTAssertEqual(body["requestId"] as? String, rid.uuidString)
    XCTAssertEqual(body["path"] as? String, "punchlists/x")
    XCTAssertEqual(body["itemIds"] as? [String], l.items.map { $0.id.uuidString })
    XCTAssertEqual(body["itemCount"] as? Int, 2)
    XCTAssertEqual(body["site"] as? String, "Costco")
    XCTAssertNil(body["changedItemIds"])
    let noSite = LiveBatchPlanner.webhookBody(requestID: rid, path: "p", plan: plan, site: nil, itemCount: 2)
    XCTAssertNil(noSite["site"])
  }

  func testFolderIsPinnedAcrossBatchesAndFinal() {
    var l = list([item(1)])
    l.liveSync = LiveSyncState(folder: "2026-12-04_101500_costco")
    l.endedAt = Date()
    XCTAssertEqual(l.uploadFolderName(), "2026-12-04_101500_costco")
  }

  func testLiveSyncStateSurvivesCodingAndOldListsDecode() throws {
    var l = list([item(1)])
    l.liveSync = LiveBatchPlanner.markingSynced(l, in: LiveSyncState(folder: "f"), at: Date(timeIntervalSince1970: 1_800_000_000))
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    let back = try dec.decode(PunchList.self, from: try enc.encode(l))
    XCTAssertEqual(back.liveSync, l.liveSync)
    // A list saved by v1.1.5 has no liveSync key.
    var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: try enc.encode(l)) as? [String: Any])
    obj.removeValue(forKey: "liveSync")
    let old = try dec.decode(PunchList.self, from: try JSONSerialization.data(withJSONObject: obj))
    XCTAssertNil(old.liveSync)
  }

  func testRemoteListJSONHasIdsAndFinalFlag() throws {
    var l = list([item(1, "a"), item(2, "b", photo: false)])
    let live = try XCTUnwrap(JSONSerialization.jsonObject(with: try PunchListRemote.listJSON(for: l)) as? [String: Any])
    XCTAssertEqual(live["final"] as? Bool, false)
    let items = try XCTUnwrap(live["items"] as? [[String: Any]])
    XCTAssertEqual(items[0]["id"] as? String, l.items[0].id.uuidString)
    XCTAssertEqual(items[0]["photo"] as? String, "item-1.jpg")
    XCTAssertNil(items[1]["photo"])
    XCTAssertNotNil(items[0]["rawTranscript"])
    l.endedAt = Date()
    let done = try XCTUnwrap(JSONSerialization.jsonObject(with: try PunchListRemote.listJSON(for: l)) as? [String: Any])
    XCTAssertEqual(done["final"] as? Bool, true)
    XCTAssertNotNil(done["endedAt"])
  }
}
