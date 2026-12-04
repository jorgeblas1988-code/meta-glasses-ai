import Foundation
import UIKit

enum JBClientError: LocalizedError {
  case webhookNotConfigured
  case githubNotConfigured
  case http(status: Int, message: String)
  case network(String)

  var errorDescription: String? {
    switch self {
    case .webhookNotConfigured: return "The JB webhook isn't set up yet. Open Settings and import the QR or paste the config."
    case .githubNotConfigured: return "The GitHub inbox token isn't set up yet. Open Settings and import the QR or paste the config."
    case .http(let s, let m): return m.isEmpty ? "HTTP \(s)" : "HTTP \(s): \(m)"
    case .network(let m): return m
    }
  }
}

/// Talks to the Send-to-JB webhook and the private glasses-ai-inbox GitHub repo.
/// Does not log tokens, secrets, or raw config.
@MainActor
final class JBClient: ObservableObject {
  static let shared = JBClient()
  static let pollInterval: TimeInterval = 10
  static let pollWindow: TimeInterval = 15 * 60

  @Published private(set) var inbox: [JBInboxItem] = []
  @Published private(set) var pending: [JBPendingRequest] = []
  @Published var lastTestStatus: String?

  var session: URLSession = .shared
  private let storeRoot: URL
  private var pollTask: Task<Void, Never>?
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

  init(storeRoot: URL? = nil) {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    self.storeRoot = storeRoot ?? docs.appendingPathComponent("JBInbox", isDirectory: true)
    try? FileManager.default.createDirectory(at: self.storeRoot, withIntermediateDirectories: true)
    inbox = Self.load(JBInboxItem.self, from: self.storeRoot.appendingPathComponent("inbox.json"))
    pending = Self.load(JBPendingRequest.self, from: self.storeRoot.appendingPathComponent("pending.json"))
      .filter { !$0.isExpired }
  }

  var pendingCount: Int { pending.filter { !$0.isExpired }.count }

  func startPollingIfNeeded() {
    pending = pending.filter { !$0.isExpired }
    persistPending()
    guard !pending.isEmpty else { return }
    startPolling()
  }

  // MARK: - Webhook

  @discardableResult
  func sendCommand(text: String, type: String = "command") async throws -> UUID {
    let config = JBLinkStore.load()
    guard config.webhookReady else { throw JBClientError.webhookNotConfigured }
    let requestId = UUID()
    let sentAt = Date()
    let body: [String: Any] = [
      "type": type,
      "text": text,
      "requestId": requestId.uuidString,
      "sentAt": ISO8601DateFormatter().string(from: sentAt),
    ]
    _ = try await postWebhook(body, config: config)
    enqueuePending(JBPendingRequest(id: requestId, type: type, text: text, sentAt: sentAt))
    return requestId
  }

  /// Sends `{type:'command', text:'test from glasses', requestId}` and returns the HTTP status.
  @discardableResult
  func testLink() async -> String {
    let config = JBLinkStore.load()
    guard config.webhookReady else {
      lastTestStatus = "Not configured"
      return lastTestStatus!
    }
    let requestId = UUID()
    let body: [String: Any] = [
      "type": "command",
      "text": "test from glasses",
      "requestId": requestId.uuidString,
    ]
    do {
      let status = try await postWebhook(body, config: config)
      lastTestStatus = "HTTP \(status)"
      enqueuePending(JBPendingRequest(id: requestId, type: "command", text: "test from glasses"))
    } catch {
      lastTestStatus = error.localizedDescription
    }
    return lastTestStatus ?? ""
  }

  func sendPunchListNotice(path: String, itemCount: Int, site: String?) async throws -> UUID {
    let config = JBLinkStore.load()
    guard config.webhookReady else { throw JBClientError.webhookNotConfigured }
    let requestId = UUID()
    var body: [String: Any] = [
      "type": "punchlist",
      "path": path,
      "itemCount": itemCount,
      "requestId": requestId.uuidString,
    ]
    if let site, !site.isEmpty { body["site"] = site }
    _ = try await postWebhook(body, config: config)
    let label = site.map { "Punch list: \($0) (\(itemCount) items)" } ?? "Punch list (\(itemCount) items)"
    enqueuePending(JBPendingRequest(id: requestId, type: "punchlist", text: label))
    return requestId
  }

  private func postWebhook(_ body: [String: Any], config: JBLinkPayload) async throws -> Int {
    guard let url = URL(string: config.webhookURL) else { throw JBClientError.webhookNotConfigured }
    var req = URLRequest(url: url, timeoutInterval: 20)
    req.httpMethod = "POST"
    req.setValue("Bearer \(config.webhookSecret)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await session.data(for: req)
    } catch {
      throw JBClientError.network(error.localizedDescription)
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      let msg = String(data: data, encoding: .utf8).map { String($0.prefix(160)) } ?? ""
      throw JBClientError.http(status: status, message: msg)
    }
    return status
  }

  // MARK: - GitHub punch-list upload

  /// Uploads photos (resized) then `list.json`. Retries with backoff. Does not delete the local copy.
  func uploadPunchList(_ list: PunchList, photos: (UUID, String) -> Data?) async throws -> String {
    let config = JBLinkStore.load()
    guard config.githubReady else { throw JBClientError.githubNotConfigured }
    let folder = "punchlists/\(list.uploadFolderName())"
    for item in list.items {
      let localName = item.photoFileNames.first
      let remoteName = "item-\(item.number).jpg"
      if let localName, let data = photos(list.id, localName) {
        let jpeg = JPEGPrep.prepared(data)
        try await putGitHubFile(
          path: "\(folder)/\(remoteName)",
          data: jpeg,
          message: "Add \(remoteName) for \(folder)",
          config: config
        )
      }
    }
    let json = try Self.remoteListJSON(for: list)
    try await putGitHubFile(
      path: "\(folder)/list.json",
      data: json,
      message: "Add list.json for \(folder)",
      config: config
    )
    return folder
  }

  static func remoteListJSON(for list: PunchList) throws -> Data {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime]
    let items: [[String: Any]] = list.items.map { item in
      var d: [String: Any] = [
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
    ]
    if let ended = list.endedAt { obj["endedAt"] = iso.string(from: ended) }
    if let site = list.site { obj["site"] = site }
    return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
  }

  private func putGitHubFile(path: String, data: Data, message: String, config: JBLinkPayload) async throws {
    var lastError: Error = JBClientError.network("upload failed")
    var delay: UInt64 = 1_000_000_000
    for attempt in 0..<5 {
      if attempt > 0 { try? await Task.sleep(nanoseconds: delay); delay = min(delay * 2, 16_000_000_000) }
      do {
        try await putGitHubFileOnce(path: path, data: data, message: message, config: config)
        return
      } catch {
        lastError = error
      }
    }
    throw lastError
  }

  private func putGitHubFileOnce(path: String, data: Data, message: String, config: JBLinkPayload) async throws {
    let encodedPath = path.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
    guard let url = URL(string: "https://api.github.com/repos/\(config.owner)/\(config.repoName)/contents/\(encodedPath)") else {
      throw JBClientError.githubNotConfigured
    }
    var req = URLRequest(url: url, timeoutInterval: 30)
    req.httpMethod = "PUT"
    applyGitHubHeaders(&req, token: config.githubToken, acceptRaw: false)
    let body: [String: Any] = [
      "message": message,
      "content": data.base64EncodedString(),
    ]
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (respData, response): (Data, URLResponse)
    do {
      (respData, response) = try await session.data(for: req)
    } catch {
      throw JBClientError.network(error.localizedDescription)
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      let msg = (try? JSONSerialization.jsonObject(with: respData) as? [String: Any]).flatMap { $0["message"] as? String } ?? ""
      throw JBClientError.http(status: status, message: msg)
    }
  }

  // MARK: - Reply polling

  func pollOnce() async -> [JBInboxItem] {
    let open = pending.filter { !$0.isExpired }
    guard !open.isEmpty else { return [] }
    let config = JBLinkStore.load()
    guard config.githubReady else { return [] }
    guard let url = URL(string: "https://api.github.com/repos/\(config.owner)/\(config.repoName)/contents/replies/latest.json") else { return [] }
    var req = URLRequest(url: url, timeoutInterval: 15)
    req.httpMethod = "GET"
    applyGitHubHeaders(&req, token: config.githubToken, acceptRaw: true)
    let data: Data
    let status: Int
    do {
      let result = try await session.data(for: req)
      data = result.0
      status = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
    } catch {
      return []
    }
    if status == 404 { return [] }
    guard (200..<300).contains(status) else { return [] }
    let replies = JBReply.parse(data)
    let wanted = Set(open.map(\.id))
    var delivered: [JBInboxItem] = []
    for reply in replies where wanted.contains(reply.requestId) {
      if inbox.contains(where: { $0.requestId == reply.requestId && $0.text == reply.text }) { continue }
      let item = JBInboxItem(requestId: reply.requestId, text: reply.text)
      inbox.insert(item, at: 0)
      if inbox.count > 50 { inbox = Array(inbox.prefix(50)) }
      pending.removeAll { $0.id == reply.requestId }
      delivered.append(item)
    }
    if !delivered.isEmpty {
      persistInbox()
      persistPending()
    }
    return delivered
  }

  func sceneBecameActive() {
    startPollingIfNeeded()
    Task { _ = await pollOnce() }
  }

  private func startPolling() {
    if pollTask != nil { return }
    beginBackground()
    pollTask = Task { [weak self] in
      let deadline = Date().addingTimeInterval(Self.pollWindow)
      while !Task.isCancelled {
        guard let self else { break }
        _ = await self.pollOnce()
        self.pending = self.pending.filter { !$0.isExpired }
        self.persistPending()
        if self.pending.isEmpty || Date() >= deadline { break }
        try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
      }
      await MainActor.run { [weak self] in
        self?.pollTask = nil
        self?.endBackground()
      }
    }
  }

  private func enqueuePending(_ request: JBPendingRequest) {
    pending.removeAll { $0.id == request.id }
    pending.append(request)
    persistPending()
    startPolling()
  }

  func expireStale() {
    let before = pending.count
    pending = pending.filter { !$0.isExpired }
    if pending.count != before { persistPending() }
  }

  // MARK: - Persistence & headers

  private func applyGitHubHeaders(_ req: inout URLRequest, token: String, acceptRaw: Bool) {
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.setValue(acceptRaw ? "application/vnd.github.raw+json" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
    req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
  }

  private func persistInbox() { Self.save(inbox, to: storeRoot.appendingPathComponent("inbox.json")) }
  private func persistPending() { Self.save(pending, to: storeRoot.appendingPathComponent("pending.json")) }

  private func beginBackground() {
    guard backgroundTask == .invalid else { return }
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "jb-reply-poll") { [weak self] in
      self?.endBackground()
    }
  }

  private func endBackground() {
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }

  private static func load<T: Decodable>(_ type: T.Type, from url: URL) -> [T] {
    guard let data = try? Data(contentsOf: url) else { return [] }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return (try? dec.decode([T].self, from: data)) ?? []
  }

  private static func save<T: Encodable>(_ value: [T], to url: URL) {
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    guard let data = try? enc.encode(value) else { return }
    try? data.write(to: url, options: .atomic)
  }
}
