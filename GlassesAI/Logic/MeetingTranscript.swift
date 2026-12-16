import Foundation

// MARK: - Session

public enum MeetingSource: String, Codable, Equatable, Sendable {
  case zoom
  case inPerson
  case phoneMic

  public var label: String {
    switch self {
    case .zoom: return "Zoom"
    case .inPerson: return "In person"
    case .phoneMic: return "Phone mic"
    }
  }
}

public struct MeetingUtterance: Codable, Equatable, Sendable, Identifiable {
  public var id: UUID
  public var speaker: String
  public var text: String
  public var at: Date

  public init(id: UUID = UUID(), speaker: String, text: String, at: Date) {
    self.id = id
    self.speaker = speaker
    self.text = text
    self.at = at
  }
}

public struct MeetingSegment: Codable, Equatable, Sendable, Identifiable {
  public var id: UUID
  public var source: MeetingSource
  public var deviceLabel: String
  public var startedAt: Date
  public var endedAt: Date?
  /// True when Zoom holds the mic and live capture is not running.
  public var capturePaused: Bool
  /// Divider shown above this segment when the source changed. Nil on the first segment.
  public var switchNote: String?
  public var lines: [MeetingUtterance]

  public init(
    id: UUID = UUID(),
    source: MeetingSource,
    deviceLabel: String,
    startedAt: Date,
    endedAt: Date? = nil,
    capturePaused: Bool = false,
    switchNote: String? = nil,
    lines: [MeetingUtterance] = []
  ) {
    self.id = id
    self.source = source
    self.deviceLabel = deviceLabel
    self.startedAt = startedAt
    self.endedAt = endedAt
    self.capturePaused = capturePaused
    self.switchNote = switchNote
    self.lines = lines
  }
}

public struct MeetingSession: Codable, Equatable, Sendable, Identifiable {
  public var id: UUID
  public var title: String
  public var startedAt: Date
  public var endedAt: Date?
  public var segments: [MeetingSegment]
  public var bookmarks: [UUID]
  public var summary: String
  public var actionItems: [String]
  public var decisions: [String]

  public init(
    id: UUID = UUID(),
    title: String,
    startedAt: Date,
    endedAt: Date? = nil,
    segments: [MeetingSegment] = [],
    bookmarks: [UUID] = [],
    summary: String = "",
    actionItems: [String] = [],
    decisions: [String] = []
  ) {
    self.id = id
    self.title = title
    self.startedAt = startedAt
    self.endedAt = endedAt
    self.segments = segments
    self.bookmarks = bookmarks
    self.summary = summary
    self.actionItems = actionItems
    self.decisions = decisions
  }

  public var isOpen: Bool { endedAt == nil }

  public func transcriptText(limit: Int = 6000) -> String {
    var parts: [String] = []
    for segment in segments {
      if let note = segment.switchNote { parts.append(note) }
      for line in segment.lines {
        parts.append("\(line.speaker): \(line.text)")
      }
    }
    let joined = parts.joined(separator: "\n")
    if joined.count <= limit { return joined }
    return String(joined.suffix(limit))
  }
}

public enum MeetingSignal: Equatable, Sendable {
  case zoomBegan
  case zoomEnded(resume: MeetingSource, device: String)
  case sourceChanged(MeetingSource, device: String)
}

public enum MeetingStep: Equatable, Sendable {
  case none
  case divider(String)
  case promptToEnd
  case ended
}

/// One meeting stays open across Zoom and in-person. Source changes append a segment; they do not start a new meeting.
public struct MeetingEngine: Equatable, Sendable {
  public var session: MeetingSession?
  public var idleLimit: TimeInterval
  public var idlePromptDue: Bool
  public private(set) var lastActivity: Date?
  /// Last input port that was accepted. Same UID never opens another segment.
  public private(set) var inputPortUID: String = ""

  public init(idleLimit: TimeInterval = 30 * 60) {
    self.idleLimit = idleLimit
    self.idlePromptDue = false
  }

  /// The route settled after startup. Rename the empty opening segment instead of logging a switch.
  public mutating func adoptInitialInput(portUID: String, source: MeetingSource, device: String) {
    let uid = portUID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !uid.isEmpty { inputPortUID = uid }
    guard var current = session, current.isOpen,
          current.segments.count == 1,
          var first = current.segments.first,
          first.lines.isEmpty, first.switchNote == nil else { return }
    first.source = source
    first.deviceLabel = device
    first.capturePaused = source == .zoom
    current.segments[0] = first
    session = current
  }

  /// One divider when the port UID changes. A repeat of the same UID is ignored.
  public mutating func noteInputPort(portUID: String, source: MeetingSource, device: String, at: Date, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> MeetingStep {
    let uid = portUID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !uid.isEmpty else { return .none }
    if uid == inputPortUID { return .none }
    inputPortUID = uid
    return signal(.sourceChanged(source, device: device), at: at, timeZone: timeZone)
  }

  public mutating func start(title: String, source: MeetingSource, device: String, at: Date) -> MeetingStep {
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let segment = MeetingSegment(source: source, deviceLabel: device, startedAt: at, capturePaused: source == .zoom)
    session = MeetingSession(
      title: name.isEmpty ? "Meeting" : name,
      startedAt: at,
      segments: [segment]
    )
    lastActivity = at
    idlePromptDue = false
    return .none
  }

  public mutating func end(at: Date) -> MeetingStep {
    guard var current = session, current.isOpen else { return .none }
    closeOpenSegment(at: at, in: &current)
    current.endedAt = at
    session = current
    idlePromptDue = false
    return .ended
  }

  public mutating func signal(_ signal: MeetingSignal, at: Date, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> MeetingStep {
    guard var current = session, current.isOpen else { return .none }
    lastActivity = at
    idlePromptDue = false
    switch signal {
    case .zoomBegan:
      if current.segments.last?.source == .zoom, current.segments.last?.capturePaused == true { return .none }
      let note = MeetingClock.divider("Switched to Zoom (paused capture)", at: at, timeZone: timeZone)
      openSegment(source: .zoom, device: "Zoom", paused: true, note: note, at: at, in: &current)
      session = current
      return .divider(note)
    case .zoomEnded(let resume, let device):
      let label = resume == .inPerson ? "in person" : resume.label.lowercased()
      let note = MeetingClock.divider("Switched to \(label)", at: at, timeZone: timeZone)
      openSegment(source: resume, device: device, paused: false, note: note, at: at, in: &current)
      session = current
      return .divider(note)
    case .sourceChanged(let source, let device):
      if let last = current.segments.last, last.source == source, last.deviceLabel == device, last.endedAt == nil {
        return .none
      }
      let note = MeetingClock.divider("Switched to \(device)", at: at, timeZone: timeZone)
      openSegment(source: source, device: device, paused: source == .zoom, note: note, at: at, in: &current)
      session = current
      return .divider(note)
    }
  }

  public mutating func addLine(speaker: String, text: String, at: Date) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard var current = session, current.isOpen, !trimmed.isEmpty else { return }
    guard var last = current.segments.last, last.endedAt == nil, !last.capturePaused else { return }
    last.lines.append(MeetingUtterance(speaker: speaker, text: trimmed, at: at))
    current.segments[current.segments.count - 1] = last
    session = current
    lastActivity = at
    idlePromptDue = false
  }

  public mutating func toggleBookmark(_ id: UUID) {
    guard var current = session else { return }
    if let index = current.bookmarks.firstIndex(of: id) {
      current.bookmarks.remove(at: index)
    } else {
      current.bookmarks.append(id)
    }
    session = current
  }

  public mutating func checkIdle(now: Date) -> MeetingStep {
    guard session?.isOpen == true, let last = lastActivity else { return .none }
    guard now.timeIntervalSince(last) >= idleLimit else { return .none }
    if idlePromptDue { return .none }
    idlePromptDue = true
    return .promptToEnd
  }

  public mutating func restoreActivity(_ date: Date) { lastActivity = date }

  public mutating func confirmIdleEnd(at: Date) -> MeetingStep {
    guard idlePromptDue else { return .none }
    return end(at: at)
  }

  public mutating func importZoom(_ cues: [ZoomCue], at: Date, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) {
    guard var current = session else { return }
    let origin = current.startedAt
    var placed = false
    for cue in cues {
      let when = cue.offset.map { origin.addingTimeInterval($0) } ?? at
      let speaker = ZoomTranscript.speakerLabel(cue.speaker)
      let line = MeetingUtterance(speaker: speaker, text: cue.text, at: when)
      if let index = current.segments.firstIndex(where: { segment in
        segment.source == .zoom && segment.startedAt <= when && (segment.endedAt == nil || when <= segment.endedAt!)
      }) {
        if current.segments[index].lines.contains(where: { abs($0.at.timeIntervalSince(when)) < 2 && $0.text == cue.text }) {
          continue
        }
        current.segments[index].lines.append(line)
        current.segments[index].lines.sort { $0.at < $1.at }
        placed = true
      }
    }
    let unplaced = cues.filter { cue in
      let when = cue.offset.map { origin.addingTimeInterval($0) } ?? at
      return !current.segments.contains { segment in
        segment.source == .zoom && segment.startedAt <= when && (segment.endedAt == nil || when <= (segment.endedAt ?? when))
      }
    }
    if !unplaced.isEmpty || (!placed && !cues.isEmpty) {
      let note = MeetingClock.divider("Imported Zoom transcript", at: at, timeZone: timeZone)
      var segment = MeetingSegment(source: .zoom, deviceLabel: "Zoom import", startedAt: at, capturePaused: true, switchNote: note)
      for cue in cues where cue.offset == nil || !placed {
        let when = cue.offset.map { origin.addingTimeInterval($0) } ?? at
        let already = current.segments.contains { seg in
          seg.source == .zoom && seg.lines.contains { abs($0.at.timeIntervalSince(when)) < 2 && $0.text == cue.text }
        }
        if already { continue }
        segment.lines.append(MeetingUtterance(speaker: ZoomTranscript.speakerLabel(cue.speaker), text: cue.text, at: when))
      }
      segment.lines.sort { $0.at < $1.at }
      if !segment.lines.isEmpty {
        closeOpenSegment(at: at, in: &current)
        current.segments.append(segment)
      }
    } else {
      for index in current.segments.indices {
        current.segments[index].lines.sort { $0.at < $1.at }
      }
    }
    session = current
  }

  private mutating func openSegment(source: MeetingSource, device: String, paused: Bool, note: String, at: Date, in current: inout MeetingSession) {
    closeOpenSegment(at: at, in: &current)
    current.segments.append(MeetingSegment(
      source: source, deviceLabel: device, startedAt: at, capturePaused: paused, switchNote: note))
  }

  private func closeOpenSegment(at: Date, in current: inout MeetingSession) {
    guard var last = current.segments.last, last.endedAt == nil else { return }
    last.endedAt = at
    current.segments[current.segments.count - 1] = last
  }
}

public enum MeetingClock {
  public static func time(_ date: Date, timeZone: TimeZone) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "h:mm a"
    return formatter.string(from: date)
  }

  public static func divider(_ action: String, at date: Date, timeZone: TimeZone) -> String {
    "\(action), \(time(date, timeZone: timeZone))"
  }
}

public enum MeetingSpeaker {
  /// "Me" when the pitch matches the enrolled profile. Otherwise "Others".
  public static func label(pitchHz: Double?, profile: VoiceProfile?) -> String {
    if let hz = pitchHz, let profile, OwnerSpeech.pitchMatches(hz: hz, profile: profile) { return "Me" }
    return "Others"
  }
}

// MARK: - Zoom import

public struct ZoomCue: Equatable, Sendable {
  public var offset: TimeInterval?
  public var speaker: String?
  public var text: String

  public init(offset: TimeInterval?, speaker: String?, text: String) {
    self.offset = offset
    self.speaker = speaker
    self.text = text
  }
}

public enum ZoomTranscript {
  public static func parse(_ raw: String) -> [ZoomCue] {
    let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
    if text.uppercased().contains("WEBVTT") || text.contains("-->") {
      return parseVTT(text)
    }
    return parsePlain(text)
  }

  public static func parseVTT(_ raw: String) -> [ZoomCue] {
    var cues: [ZoomCue] = []
    let blocks = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
    for block in blocks {
      let lines = block.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
      guard let stamp = lines.first(where: { $0.contains("-->") }) else { continue }
      let offset = startOffset(stamp)
      let body = lines.drop { !$0.contains("-->") }.dropFirst()
      let joined = body.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !joined.isEmpty else { continue }
      let (speaker, text) = splitSpeaker(joined)
      cues.append(ZoomCue(offset: offset, speaker: speaker, text: text))
    }
    return cues
  }

  public static func parsePlain(_ raw: String) -> [ZoomCue] {
    var cues: [ZoomCue] = []
    for line in raw.split(whereSeparator: \.isNewline) {
      let trimmed = String(line).trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.uppercased() == "WEBVTT" { continue }
      if let offset = leadingTimestamp(trimmed) {
        let rest = String(trimmed.drop { $0.isNumber || $0 == ":" || $0 == "." || $0 == "," }).trimmingCharacters(in: .whitespaces)
        let (speaker, text) = splitSpeaker(rest)
        if !text.isEmpty { cues.append(ZoomCue(offset: offset, speaker: speaker, text: text)) }
      } else {
        let (speaker, text) = splitSpeaker(trimmed)
        if !text.isEmpty { cues.append(ZoomCue(offset: nil, speaker: speaker, text: text)) }
      }
    }
    return cues
  }

  public static func speakerLabel(_ name: String?) -> String {
    let folded = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if folded.isEmpty { return "Others" }
    if folded == "me" || folded == "jorge" { return "Me" }
    return "Others"
  }

  static func startOffset(_ stamp: String) -> TimeInterval? {
    let start = stamp.split(separator: "-").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? stamp
    return timestamp(start)
  }

  static func timestamp(_ text: String) -> TimeInterval? {
    let parts = text.split { $0 == ":" || $0 == "." || $0 == "," }.map(String.init)
    let numbers = parts.compactMap(Double.init)
    if numbers.count == 4 {
      return numbers[0] * 3600 + numbers[1] * 60 + numbers[2] + numbers[3] / 1000
    }
    if numbers.count == 3 {
      if text.filter({ $0 == ":" }).count == 2 {
        return numbers[0] * 3600 + numbers[1] * 60 + numbers[2]
      }
      return numbers[0] * 60 + numbers[1] + numbers[2] / 1000
    }
    return nil
  }

  static func leadingTimestamp(_ line: String) -> TimeInterval? {
    let head = line.prefix { $0.isNumber || $0 == ":" || $0 == "." || $0 == "," }
    guard head.contains(":") else { return nil }
    return timestamp(String(head))
  }

  static func splitSpeaker(_ line: String) -> (String?, String) {
    guard let colon = line.firstIndex(of: ":") else { return (nil, line) }
    let name = line[..<colon].trimmingCharacters(in: .whitespaces)
    let rest = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    guard !name.isEmpty, !rest.isEmpty, name.count < 40, !name.contains(" ") else { return (nil, line) }
    if name.contains(where: { $0.isNumber }) { return (nil, line) }
    return (name, rest)
  }
}

/// Feature flag only. No client id, secret, or token is compiled into the app.
public enum ZoomCloudTranscript {
  public static let enabled = false

  public static var status: String {
    "Zoom cloud download is off. The app does not store a Zoom login. Import a .vtt or .txt after the meeting."
  }
}

// MARK: - Notes and search

public struct MeetingNotes: Equatable, Sendable {
  public var summary: String
  public var actionItems: [String]
  public var decisions: [String]

  public init(summary: String = "", actionItems: [String] = [], decisions: [String] = []) {
    self.summary = summary
    self.actionItems = actionItems
    self.decisions = decisions
  }

  public static func parse(_ raw: String) -> MeetingNotes {
    var summary: [String] = []
    var actions: [String] = []
    var decisions: [String] = []
    var bucket = "summary"
    for line in raw.split(whereSeparator: \.isNewline) {
      let trimmed = String(line).trimmingCharacters(in: .whitespaces)
      let head = trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ":# "))
      if head == "summary" { bucket = "summary"; continue }
      if head == "actions" || head == "action items" { bucket = "actions"; continue }
      if head == "decisions" { bucket = "decisions"; continue }
      let body = trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : trimmed
      guard !body.isEmpty else { continue }
      switch bucket {
      case "actions": actions.append(body)
      case "decisions": decisions.append(body)
      default: summary.append(body)
      }
    }
    return MeetingNotes(summary: summary.joined(separator: " "), actionItems: actions, decisions: decisions)
  }

  public static let promptPreamble = """
  Summarize this meeting transcript. Reply in this exact shape:
  SUMMARY:
  one short paragraph
  ACTIONS:
  - item
  DECISIONS:
  - item
  Use the spoken lines only. Do not mention device switches, log markers, or timestamps. Do not invent people or tasks. If there is nothing to add, leave ACTIONS and DECISIONS empty.
  """

  public static func markdown(_ session: MeetingSession) -> String {
    var lines: [String] = ["# \(session.title)", ""]
    if !session.summary.isEmpty { lines.append(session.summary); lines.append("") }
    if !session.actionItems.isEmpty {
      lines.append("## Action items")
      lines.append(contentsOf: session.actionItems.map { "- \($0)" })
      lines.append("")
    }
    if !session.decisions.isEmpty {
      lines.append("## Decisions")
      lines.append(contentsOf: session.decisions.map { "- \($0)" })
      lines.append("")
    }
    lines.append("## Transcript")
    for segment in session.segments {
      if let note = segment.switchNote { lines.append(""); lines.append(note) }
      let title = segment.capturePaused ? "\(segment.source.label) (paused capture)" : segment.deviceLabel
      lines.append("### \(title)")
      for line in segment.lines {
        let mark = session.bookmarks.contains(line.id) ? " *" : ""
        lines.append("\(MeetingClock.time(line.at, timeZone: .current)) \(line.speaker): \(line.text)\(mark)")
      }
    }
    return lines.joined(separator: "\n")
  }
}

public enum MeetingSearch {
  public static func filter(_ sessions: [MeetingSession], query: String) -> [MeetingSession] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !needle.isEmpty else { return sessions }
    return sessions.filter { session in
      if session.title.lowercased().contains(needle) { return true }
      return session.segments.contains { segment in
        segment.lines.contains { $0.text.lowercased().contains(needle) || $0.speaker.lowercased().contains(needle) }
      }
    }
  }
}

public enum MeetingArchive {
  public static func data(_ sessions: [MeetingSession]) throws -> Data {
    try JSONEncoder().encode(sessions)
  }

  public static func sessions(from data: Data) throws -> [MeetingSession] {
    try JSONDecoder().decode([MeetingSession].self, from: data)
  }

  public static func looksLikeAudio(_ data: Data) -> Bool {
    guard let text = String(data: data, encoding: .utf8)?.lowercased() else { return false }
    return text.contains("\"wav\"") || text.contains("\"audio\"") || text.hasPrefix("riff")
  }
}

/// Route notifications during Bluetooth setup often repeat the same glasses port.
/// Same port UID is never a switch. A different port is held until the notifications quiet down.
/// Start Meeting returns before any audio work. Route changes during startup are ignored.
public struct MeetingStartMachine: Equatable, Sendable {
  public enum Phase: Equatable, Sendable {
    case idle
    case starting
    case listening(String)
    case failed(String)
  }

  public private(set) var phase: Phase = .idle
  public private(set) var ignoredRoutes = 0

  public init() {}

  public mutating func tapStart() {
    switch phase {
    case .idle, .failed:
      phase = .starting
    case .starting, .listening:
      break
    }
  }

  public mutating func routeWhileStarting() {
    if case .starting = phase { ignoredRoutes += 1 }
  }

  public mutating func captureReady(device: String) {
    guard case .starting = phase else { return }
    let name = device.trimmingCharacters(in: .whitespacesAndNewlines)
    phase = .listening(name.isEmpty ? "microphone" : name)
  }

  public mutating func captureFailed(_ message: String) {
    let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
    phase = .failed(text.isEmpty ? "The microphone didn't start." : text)
  }
}

/// Speech request state. Buffers that arrive before the request is open are dropped, not crashed on.
public struct MeetingSpeechPipe: Equatable, Sendable {
  public private(set) var requestOpen = false
  public private(set) var buffers = 0
  public private(set) var live = ""
  public private(set) var lines: [String] = []

  public init() {}

  public mutating func openRequest() { requestOpen = true }

  public mutating func closeRequest() {
    requestOpen = false
  }

  /// False when the buffer cannot be appended yet.
  @discardableResult
  public mutating func append(frames: Int) -> Bool {
    guard requestOpen, frames > 0 else { return false }
    buffers += 1
    return true
  }

  public mutating func partial(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard requestOpen, !trimmed.isEmpty else { return }
    live = trimmed
  }

  public mutating func commit() {
    let trimmed = live.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    lines.append(trimmed)
    live = ""
  }
}

public struct RouteChangeGate: Equatable, Sendable {
  public static let debounce: TimeInterval = 0.6
  public private(set) var portUID: String = ""
  public private(set) var stagedUID: String = ""
  public private(set) var lastNotification: Date?

  public init() {}

  /// True only when the meeting should log a switch and restart capture once.
  public mutating func note(uid: String, at: Date) -> Bool {
    let uid = uid.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !uid.isEmpty else { return false }
    if uid == portUID {
      stagedUID = ""
      return false
    }
    if let last = lastNotification, at.timeIntervalSince(last) < Self.debounce {
      stagedUID = uid
      lastNotification = at
      return false
    }
    lastNotification = at
    portUID = uid
    stagedUID = ""
    return true
  }

  /// Commit a port that arrived inside the debounce window, once the window has passed.
  public mutating func flush(at: Date) -> Bool {
    guard !stagedUID.isEmpty, stagedUID != portUID else {
      stagedUID = ""
      return false
    }
    if let last = lastNotification, at.timeIntervalSince(last) < Self.debounce { return false }
    portUID = stagedUID
    stagedUID = ""
    lastNotification = at
    return true
  }

  public mutating func reset(uid: String) {
    portUID = uid.trimmingCharacters(in: .whitespacesAndNewlines)
    stagedUID = ""
    lastNotification = nil
  }
}

/// Meeting capture takes the audio session exclusively so music and video pause.
public enum MeetingAudioPolicy {
  public static let mixesWithOthers = false
  public static let ducksOthers = false
  public static let notifiesOthersWhenMeetingEnds = true
  /// Spoken lines only. Switch markers are not part of the transcript the notes model sees.
  public static let emptyNotes = "No speech captured yet"
  public static let audibleFloor: Float = 0.02
  public static let silenceLimit: TimeInterval = 5

  public static func interruptsOtherPlayback() -> Bool {
    !mixesWithOthers && !ducksOthers && notifiesOthersWhenMeetingEnds
  }

  public static func spokenText(_ session: MeetingSession) -> String {
    session.segments
      .flatMap(\.lines)
      .map { "\($0.speaker): \($0.text)" }
      .joined(separator: "\n")
  }

  /// Nil when there is speech to summarize. Otherwise the placeholder, with no bullets.
  public static func placeholderIfSilent(_ session: MeetingSession) -> MeetingNotes? {
    let spoken = spokenText(session).trimmingCharacters(in: .whitespacesAndNewlines)
    guard spoken.isEmpty else { return nil }
    return MeetingNotes(summary: emptyNotes, actionItems: [], decisions: [])
  }
}

public enum MeetingSourceMap {
  public static func source(for kind: AudioDeviceKind) -> MeetingSource {
    kind == .builtInMic || kind == .builtInSpeaker ? .phoneMic : .inPerson
  }
}

public struct MeetingPreferences: Equatable, Sendable {
  public static let defaultIdleMinutes = 30
  public var saveOnDevice: Bool
  public var idleMinutes: Int
  public var preferredDevice: PreferredAudioDevice

  public init(saveOnDevice: Bool = false, idleMinutes: Int = MeetingPreferences.defaultIdleMinutes, preferredDevice: PreferredAudioDevice = .automatic) {
    self.saveOnDevice = saveOnDevice
    self.idleMinutes = min(180, max(5, idleMinutes))
    self.preferredDevice = preferredDevice
  }

  public var idleLimit: TimeInterval { TimeInterval(idleMinutes * 60) }

  public static func load(_ d: UserDefaults = .standard) -> MeetingPreferences {
    let idle = d.object(forKey: Keys.idleMinutes) == nil ? defaultIdleMinutes : d.integer(forKey: Keys.idleMinutes)
    let preferred = PreferredAudioDevice(rawValue: d.string(forKey: Keys.preferred) ?? "") ?? .automatic
    return MeetingPreferences(
      saveOnDevice: d.bool(forKey: Keys.save),
      idleMinutes: idle == 0 ? defaultIdleMinutes : idle,
      preferredDevice: preferred
    )
  }

  public func save(_ d: UserDefaults = .standard) {
    d.set(saveOnDevice, forKey: Keys.save)
    d.set(idleMinutes, forKey: Keys.idleMinutes)
    d.set(preferredDevice.rawValue, forKey: Keys.preferred)
  }

  public enum Keys {
    public static let save = "meeting.saveOnDevice"
    public static let idleMinutes = "meeting.idleMinutes"
    public static let preferred = "meeting.preferredDevice"
    public static let archive = "meeting.archive"
  }
}
