import Foundation

/// HTTP client for Jarvis on the ROG Ally (LAN or Tailscale, port 8765).
/// Contract (implemented by the Ally side):
///   GET  /v1/health  -> {"ok": true, "version": "1", "speaker_id_enrolled": true}
///   POST /v1/voice   -> {"status": "ok"|"ignored_speaker"|"empty", "transcript", "reply_text", ...}
/// The Bearer token is read from the Keychain by the caller and is never logged.
final class JarvisBridgeClient: @unchecked Sendable {
  static let shared = JarvisBridgeClient()
  static let tokenAccount = "jarvisBearerToken"

  struct HealthReport {
    var endpoint: JarvisBridge.Endpoint
    var health: JarvisBridge.Health
    var summary: String {
      "\(endpoint.kind.rawValue) reachable (\(endpoint.baseURL)) — version \(health.version), speaker ID \(health.speakerIDEnrolled ? "enrolled" : "not enrolled")"
    }
  }

  private let lock = NSLock()
  private var cachedBase: String?
  private var cachedAt: Date?

  private let session: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.waitsForConnectivity = false
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: c)
  }()

  static var savedToken: String? { KeychainStore.get(account: tokenAccount) }

  private func cached() -> (String?, Date?) {
    lock.lock(); defer { lock.unlock() }
    return (cachedBase, cachedAt)
  }

  private func remember(_ base: String?) {
    lock.lock(); defer { lock.unlock() }
    cachedBase = base
    cachedAt = base == nil ? nil : Date()
  }

  private func orderedEndpoints(lanURL: String, tailscaleURL: String) -> [JarvisBridge.Endpoint] {
    let eps = JarvisBridge.endpoints(lanURL: lanURL, tailscaleURL: tailscaleURL)
    let (base, at) = cached()
    return JarvisBridge.probeOrder(endpoints: eps, cachedBaseURL: base, cachedAt: at)
  }

  /// GET /v1/health on each endpoint in order. Returns the first that answers 200 with ok = true.
  func probeHealth(lanURL: String, tailscaleURL: String, token: String?) async -> (report: HealthReport?, failures: [String]) {
    var failures: [String] = []
    let eps = JarvisBridge.endpoints(lanURL: lanURL, tailscaleURL: tailscaleURL)
    guard !eps.isEmpty else { return (nil, ["No Ally URL configured"]) }
    for ep in orderedEndpoints(lanURL: lanURL, tailscaleURL: tailscaleURL) {
      guard let url = JarvisBridge.url(base: ep.baseURL, path: JarvisBridge.healthPath) else {
        failures.append("\(ep.kind.rawValue): invalid URL"); continue
      }
      var req = URLRequest(url: url, timeoutInterval: ep.healthTimeout)
      req.httpMethod = "GET"
      for (k, v) in JarvisBridge.healthHeaders(bearerToken: token) { req.setValue(v, forHTTPHeaderField: k) }
      do {
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200, let h = JarvisBridge.decodeHealth(data), h.ok {
          remember(ep.baseURL)
          return (HealthReport(endpoint: ep, health: h), failures)
        }
        failures.append("\(ep.kind.rawValue): HTTP \(code)")
      } catch {
        failures.append("\(ep.kind.rawValue): \(Self.shortError(error))")
      }
    }
    remember(nil)
    return (nil, failures)
  }

  /// Finds a reachable Ally (cached URL, then LAN ~1.5 s, then Tailscale ~2 s) and POSTs the WAV.
  func sendVoice(
    wav: Data, source: JarvisAudioSource, pushToTalk: Bool,
    lanURL: String, tailscaleURL: String, token: String?
  ) async -> (outcome: JarvisBridge.Outcome, via: JarvisBridge.EndpointKind?) {
    let body = JarvisBridge.wav16kMono(wav) ?? wav
    let health = await probeHealth(lanURL: lanURL, tailscaleURL: tailscaleURL, token: token)
    guard let report = health.report else {
      return (.fallback("Ally unreachable — " + health.failures.joined(separator: "; ")), nil)
    }
    let ep = report.endpoint
    guard let url = JarvisBridge.url(base: ep.baseURL, path: JarvisBridge.voicePath) else {
      return (.fallback("invalid Ally URL"), ep.kind)
    }
    var req = URLRequest(url: url, timeoutInterval: JarvisBridge.voiceTimeout)
    req.httpMethod = "POST"
    for (k, v) in JarvisBridge.voiceHeaders(bearerToken: token, source: source, pushToTalk: pushToTalk) {
      req.setValue(v, forHTTPHeaderField: k)
    }
    req.httpBody = body
    do {
      let (data, resp) = try await session.data(for: req)
      let code = (resp as? HTTPURLResponse)?.statusCode
      let outcome = JarvisBridge.outcome(httpStatus: code, body: data, transportError: nil)
      if case .fallback = outcome, let code, code >= 500 { remember(nil) }
      return (outcome, ep.kind)
    } catch {
      remember(nil)
      return (.fallback(Self.shortError(error)), ep.kind)
    }
  }

  static func shortError(_ error: Error) -> String {
    if let u = error as? URLError {
      switch u.code {
      case .timedOut: return "timed out"
      case .cannotConnectToHost: return "connection refused"
      case .cannotFindHost: return "host not found"
      case .notConnectedToInternet: return "offline"
      case .appTransportSecurityRequiresSecureConnection: return "blocked by App Transport Security"
      default: return u.localizedDescription
      }
    }
    return error.localizedDescription
  }
}

/// Shared signal from the "Talk to Jarvis" App Intent (Action Button / Shortcuts / Lock Screen)
/// to the assistant. The flag survives a cold launch where the intent runs before the UI subscribes.
@MainActor
enum JarvisPushToTalkSignal {
  static let notification = Notification.Name("GlassesAI.talkToJarvis")
  private(set) static var pending = false

  static func request() {
    pending = true
    NotificationCenter.default.post(name: notification, object: nil)
  }

  static func consume() -> Bool {
    defer { pending = false }
    return pending
  }
}
