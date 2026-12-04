import Foundation

/// One field-note captured during Punch List mode: a photo (when the glasses camera delivered one)
/// plus a description, tagged with the irrigation controller and station. Built for later manual
/// entry into the existing punch-list site; this app does not upload anywhere.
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

public struct PunchList: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var title: String
  public var startedAt: Date
  public var endedAt: Date?
  public var currentController: String?
  public var items: [PunchItem]

  public init(
    id: UUID = UUID(),
    title: String,
    startedAt: Date = Date(),
    endedAt: Date? = nil,
    currentController: String? = nil,
    items: [PunchItem] = []
  ) {
    self.id = id
    self.title = title
    self.startedAt = startedAt
    self.endedAt = endedAt
    self.currentController = PunchItem.cleanTag(currentController)
    self.items = items
  }

  public var nextNumber: Int { (items.map(\.number).max() ?? 0) + 1 }
  public var pendingCount: Int { items.filter { $0.status == .pendingAI }.count }

  public static func defaultTitle(startedAt: Date, timeZone: TimeZone = .current) -> String {
    let f = DateFormatter()
    f.timeZone = timeZone
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "MMM d, yyyy, h:mm a"
    return "Punch list — \(f.string(from: startedAt))"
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
