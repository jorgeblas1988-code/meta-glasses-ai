import Foundation

/// What has already been pushed to JB for a punch list that is still being recorded.
public struct LiveSyncState: Codable, Equatable, Sendable {
  /// Fixed GitHub folder leaf (under punchlists/) used by every batch AND the final upload.
  public var folder: String?
  /// itemId → fingerprint of the content JB has been told about.
  public var items: [String: String] = [:]
  /// itemId → remote photo file name already on GitHub (e.g. "item-3.jpg").
  public var photos: [String: String] = [:]
  public var site: String?
  public var lastBatchAt: Date?

  public init(folder: String? = nil) { self.folder = folder }
}

public enum LiveSyncPolicy {
  /// Seconds between batches while a punch list is active.
  public static let interval: TimeInterval = 90

  public static func isDue(now: Date, lastRun: Date?, interval: TimeInterval = interval) -> Bool {
    guard let lastRun else { return true }
    return now.timeIntervalSince(lastRun) >= interval
  }
}

public struct LiveBatchPlan: Equatable, Sendable {
  public struct PhotoUpload: Equatable, Sendable {
    public var itemID: UUID
    public var remoteName: String
  }
  /// Items JB has never been told about.
  public var newItemIDs: [UUID] = []
  /// Items JB knows whose content changed since (e.g. details filled in later).
  public var changedItemIDs: [UUID] = []
  /// Items JB knows that were removed (undo).
  public var removedItemIDs: [String] = []
  /// Photos not on GitHub yet (new items, or an item number that now maps to a different photo).
  public var photoUploads: [PhotoUpload] = []
  public var siteChanged = false

  /// ids the webhook announces: new + changed.
  public var notifyItemIDs: [UUID] { newItemIDs + changedItemIDs }
  public var needsWebhook: Bool { !notifyItemIDs.isEmpty }
  /// list.json / photos have to be pushed (a removal or site change alone does not wake JB).
  public var needsUpload: Bool { needsWebhook || !removedItemIDs.isEmpty || !photoUploads.isEmpty || siteChanged }
  public var isEmpty: Bool { !needsUpload }
}

public enum LiveBatchPlanner {
  public static func remotePhotoName(_ item: PunchItem) -> String? {
    item.photoFileNames.isEmpty ? nil : "item-\(item.number).jpg"
  }

  /// Everything that matters to JB about an item. Same fingerprint = nothing to resend.
  public static func fingerprint(_ item: PunchItem) -> String {
    [
      String(item.number), item.controller ?? "", item.station ?? "", item.description, item.status.rawValue,
      item.photoFileNames.isEmpty ? "nophoto" : "photo",
    ].joined(separator: "\u{1F}")
  }

  public static func plan(for list: PunchList) -> LiveBatchPlan {
    let state = list.liveSync ?? LiveSyncState()
    var plan = LiveBatchPlan()
    let currentIDs = Set(list.items.map { $0.id.uuidString })
    for item in list.items {
      let key = item.id.uuidString
      if let known = state.items[key] {
        if known != fingerprint(item) { plan.changedItemIDs.append(item.id) }
      } else {
        plan.newItemIDs.append(item.id)
      }
      if let remote = remotePhotoName(item), state.photos[key] != remote {
        plan.photoUploads.append(.init(itemID: item.id, remoteName: remote))
      }
    }
    plan.removedItemIDs = state.items.keys.filter { !currentIDs.contains($0) }.sorted()
    plan.siteChanged = (state.site ?? "") != (list.site ?? "") && !(state.items.isEmpty && list.site == nil)
    return plan
  }

  /// State after photos were uploaded (photos are remembered even if the webhook then fails).
  public static func markingPhotos(_ uploads: [LiveBatchPlan.PhotoUpload], in state: LiveSyncState) -> LiveSyncState {
    var s = state
    for u in uploads { s.photos[u.itemID.uuidString] = u.remoteName }
    return s
  }

  /// State after list.json was pushed and (when needed) the webhook accepted the batch.
  public static func markingSynced(_ list: PunchList, in state: LiveSyncState, at date: Date = Date()) -> LiveSyncState {
    var s = state
    s.items = Dictionary(uniqueKeysWithValues: list.items.map { ($0.id.uuidString, fingerprint($0)) })
    s.site = list.site
    s.lastBatchAt = date
    return s
  }

  /// Webhook body for a batch.
  public static func webhookBody(requestID: UUID, path: String, plan: LiveBatchPlan, site: String?, itemCount: Int) -> [String: Any] {
    var body: [String: Any] = [
      "type": "punchlist_items",
      "requestId": requestID.uuidString,
      "path": path,
      "itemIds": plan.notifyItemIDs.map(\.uuidString),
      "itemCount": itemCount,
    ]
    if let site, !site.isEmpty { body["site"] = site }
    if !plan.changedItemIDs.isEmpty { body["changedItemIds"] = plan.changedItemIDs.map(\.uuidString) }
    return body
  }
}

/// list.json as JB reads it from GitHub.
public enum PunchListRemote {
  public static func listJSON(for list: PunchList) throws -> Data {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime]
    let items: [[String: Any]] = list.items.map { item in
      var d: [String: Any] = [
        "id": item.id.uuidString,
        "n": item.number,
        "description": item.description.isEmpty ? item.rawTranscript : item.description,
        "rawTranscript": item.rawTranscript,
        "timestamp": iso.string(from: item.createdAt),
      ]
      if let c = item.controller { d["controller"] = c }
      if let s = item.station { d["station"] = s }
      if !item.photoFileNames.isEmpty { d["photo"] = "item-\(item.number).jpg" }
      return d
    }
    var obj: [String: Any] = [
      "startedAt": iso.string(from: list.startedAt),
      "items": items,
      "final": list.endedAt != nil,
    ]
    if let ended = list.endedAt { obj["endedAt"] = iso.string(from: ended) }
    if let site = list.site { obj["site"] = site }
    return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
  }
}
