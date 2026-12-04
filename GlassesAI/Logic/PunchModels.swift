import Foundation

/// One field-note captured during Punch List mode: a photo (when the glasses camera delivered one)
/// plus a description, tagged with the irrigation controller and station. Built for later manual
/// entry into the existing punch-list site, or upload to the Send-to-JB inbox repo when asked.
public struct PunchItem: Codable, Equatable, Identifiable, Sendable {
  public enum Status: String, Codable, Sendable {
    case complete
    case pendingAI
  }

  public var id: UUID
  public var number: Int
  public var createdAt: Date
  public var controller: String?
  public var station: String?
  public var description: String
  public var rawTranscript: String
  public var photoFileNames: [String]
  public var status: Status
  public var aiError: String?

  public init(
    id: UUID = UUID(),
    number: Int,
    createdAt: Date = Date(),
    controller: String?,
    station: String?,
    description: String,
    rawTranscript: String,
    photoFileNames: [String] = [],
    status: Status = .complete,
    aiError: String? = nil
  ) {
    self.id = id
    self.number = number
    self.createdAt = createdAt
    self.controller = PunchItem.cleanTag(controller)
    self.station = PunchItem.cleanTag(station)
    self.description = description.trimmingCharacters(in: .whitespacesAndNewlines)
    self.rawTranscript = rawTranscript
    self.photoFileNames = photoFileNames
    self.status = status
    self.aiError = aiError
  }

  /// Display line, e.g. "A / Sta 12 — Broken sprinkler head".
  public var summary: String {
    var parts: [String] = []
    if let c = controller, !c.isEmpty { parts.append(c) }
    if let s = station, !s.isEmpty { parts.append("Sta \(s)") }
    let head = parts.isEmpty ? "Untagged" : parts.joined(separator: " / ")
    let body = description.isEmpty ? rawTranscript : description
    return body.isEmpty ? head : "\(head) — \(body)"
  }

  public var exportPhotoName: String { "item-\(String(format: "%02d", number)).jpg" }

  public static func cleanTag(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return nil }
    let lowered = t.lowercased()
    if ["null", "none", "n/a", "na", "unknown", "unspecified"].contains(lowered) { return nil }
    return t
  }
}

public enum PunchUploadStatus: String, Codable, Sendable {
  case local
  case pending
  case uploaded
  case failed
}

public struct PunchList: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var title: String
  public var startedAt: Date
  public var endedAt: Date?
  public var currentController: String?
  public var items: [PunchItem]
  public var site: String?
  public var uploadStatus: PunchUploadStatus
  public var remotePath: String?
  public var uploadError: String?
  /// What was already pushed to JB while the list was being recorded (nil for lists that never synced live).
  public var liveSync: LiveSyncState?

  public init(
    id: UUID = UUID(),
    title: String,
    startedAt: Date = Date(),
    endedAt: Date? = nil,
    currentController: String? = nil,
    items: [PunchItem] = [],
    site: String? = nil,
    uploadStatus: PunchUploadStatus = .local,
    remotePath: String? = nil,
    uploadError: String? = nil
  ) {
    self.id = id
    self.title = title
    self.startedAt = startedAt
    self.endedAt = endedAt
    self.currentController = PunchItem.cleanTag(currentController)
    self.items = items
    self.site = PunchItem.cleanTag(site)
    self.uploadStatus = uploadStatus
    self.remotePath = remotePath
    self.uploadError = uploadError
  }

  enum CodingKeys: String, CodingKey {
    case id, title, startedAt, endedAt, currentController, items
    case site, uploadStatus, remotePath, uploadError, liveSync
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    title = try c.decode(String.self, forKey: .title)
    startedAt = try c.decode(Date.self, forKey: .startedAt)
    endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
    currentController = try c.decodeIfPresent(String.self, forKey: .currentController)
    items = try c.decodeIfPresent([PunchItem].self, forKey: .items) ?? []
    site = try c.decodeIfPresent(String.self, forKey: .site)
    uploadStatus = try c.decodeIfPresent(PunchUploadStatus.self, forKey: .uploadStatus) ?? .local
    remotePath = try c.decodeIfPresent(String.self, forKey: .remotePath)
    uploadError = try c.decodeIfPresent(String.self, forKey: .uploadError)
    liveSync = try c.decodeIfPresent(LiveSyncState.self, forKey: .liveSync)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(title, forKey: .title)
    try c.encode(startedAt, forKey: .startedAt)
    try c.encodeIfPresent(endedAt, forKey: .endedAt)
    try c.encodeIfPresent(currentController, forKey: .currentController)
    try c.encode(items, forKey: .items)
    try c.encodeIfPresent(site, forKey: .site)
    try c.encode(uploadStatus, forKey: .uploadStatus)
    try c.encodeIfPresent(remotePath, forKey: .remotePath)
    try c.encodeIfPresent(uploadError, forKey: .uploadError)
    try c.encodeIfPresent(liveSync, forKey: .liveSync)
  }

  public var nextNumber: Int { (items.map(\.number).max() ?? 0) + 1 }
  public var pendingCount: Int { items.filter { $0.status == .pendingAI }.count }
  public var needsUpload: Bool { uploadStatus == .pending || uploadStatus == .failed }

  public static func defaultTitle(startedAt: Date, timeZone: TimeZone = .current) -> String {
    let f = DateFormatter()
    f.timeZone = timeZone
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "MMM d, yyyy, h:mm a"
    return "Punch list — \(f.string(from: startedAt))"
  }

  /// Folder leaf under punchlists/, e.g. "2026-12-04_111500_costco-murrieta".
  public func uploadFolderName(now: Date = Date(), timeZone: TimeZone = .current) -> String {
    // Live batches pin the folder on their first push; every later upload (including the final one) reuses it.
    if let pinned = liveSync?.folder, !pinned.isEmpty { return pinned }
    let f = DateFormatter()
    f.timeZone = timeZone
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd_HHmmss"
    let stamp = f.string(from: endedAt ?? now)
    return "\(stamp)_\(PunchList.siteSlug(site))"
  }

  public static func siteSlug(_ site: String?) -> String {
    let raw = (site ?? "").lowercased()
    var out = ""
    var dash = false
    for ch in raw {
      if ch.isLetter || ch.isNumber {
        out.append(ch)
        dash = false
      } else if !dash && !out.isEmpty {
        out.append("-")
        dash = true
      }
    }
    while out.hasSuffix("-") { out.removeLast() }
    return out.isEmpty ? "untitled" : out
  }
}

/// Fields the AI (or the offline fallback parser) extracted from one utterance.
public struct PunchExtraction: Equatable, Sendable {
  public var controller: String?
  public var station: String?
  public var description: String

  public init(controller: String? = nil, station: String? = nil, description: String = "") {
    self.controller = PunchItem.cleanTag(controller)
    self.station = PunchItem.cleanTag(station)
    self.description = description.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Apply "current controller" memory: a spoken controller becomes the new current; otherwise
  /// the previous current is filled in. Station is never remembered across items.
  public func resolved(currentController: String?) -> (extraction: PunchExtraction, newCurrent: String?) {
    var next = self
    if let c = controller {
      return (next, c)
    }
    if let current = PunchItem.cleanTag(currentController) {
      next.controller = current
      return (next, current)
    }
    return (next, currentController)
  }

  /// True when the speaker only named a controller and didn't describe a problem or station.
  public var isControllerOnly: Bool {
    controller != nil && station == nil && description.isEmpty
  }
}
