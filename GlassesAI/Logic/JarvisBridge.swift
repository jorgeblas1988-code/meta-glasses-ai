import Foundation

/// Which microphone/speaker the iPhone is using right now. Sent to the Ally as `X-Jarvis-Source`.
public enum JarvisAudioSource: String, Codable, Sendable, CaseIterable {
  case glasses = "ios-glasses"
  case airpods = "ios-airpods"
  case iphone = "ios-iphone"

  public var label: String {
    switch self {
    case .glasses: return "Meta glasses"
    case .airpods: return "AirPods / Bluetooth headset"
    case .iphone: return "iPhone mic"
    }
  }
}

extension AudioOutputGuard {
  /// Classifies the active audio route for Jarvis.
  ///  * Bluetooth HFP whose name looks like Meta / Ray-Ban / Oakley glasses -> `ios-glasses`
  ///  * any other Bluetooth HFP (AirPods, Beats, generic Bluetooth headset) -> `ios-airpods`
  ///  * built-in mic / speaker / receiver (or nothing) -> `ios-iphone`
  /// The input port decides when it is known; otherwise the output port is used.
  public static func jarvisSource(
    inputName: String, inputType: String, outputName: String = "", outputType: String = ""
  ) -> JarvisAudioSource {
    if isBluetoothHFP(portType: inputType) { return bluetoothSource(name: inputName) }
    if isBluetoothHFP(portType: outputType) { return bluetoothSource(name: outputName) }
    return .iphone
  }

  public static func isBluetoothHFP(portType: String) -> Bool {
    let t = portType.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "").lowercased()
    return t.contains("bluetoothhfp")
  }

  /// True when a Bluetooth device name looks like Meta smart glasses.
  public static func isGlassesName(_ name: String) -> Bool {
    let n = name.lowercased()
    let markers = ["meta", "ray-ban", "rayban", "ray ban", "oakley", "glass"]
    return markers.contains { n.contains($0) }
  }

  static func bluetoothSource(name: String) -> JarvisAudioSource {
    isGlassesName(name) ? .glasses : .airpods
  }
}

/// Pure helpers for the Jarvis Bridge (iPhone -> Jarvis on the ROG Ally, HTTP port 8765).
public enum JarvisBridge {
  public static let healthPath = "/v1/health"
  public static let voicePath = "/v1/voice"
  public static let lanHealthTimeout: TimeInterval = 1.5
  public static let tailscaleHealthTimeout: TimeInterval = 2.0
  /// Voice calls run STT + reply + TTS on the Ally, so they get a longer budget than health checks.
  public static let voiceTimeout: TimeInterval = 30
  /// How long a base URL that answered /v1/health is reused before probing again.
  public static let cacheLifetime: TimeInterval = 60

  public enum EndpointKind: String, Sendable {
    case lan = "LAN"
    case tailscale = "Tailscale"
  }

  public struct Endpoint: Equatable, Sendable {
    public var kind: EndpointKind
    public var baseURL: String
    public var healthTimeout: TimeInterval
    public init(kind: EndpointKind, baseURL: String, healthTimeout: TimeInterval) {
      self.kind = kind
      self.baseURL = baseURL
      self.healthTimeout = healthTimeout
    }
  }

  /// Trims, adds `http://` when no scheme was typed, drops trailing slashes and a trailing
  /// `/v1`, `/v1/health` or `/v1/voice` so users can paste either form. Nil when empty/invalid.
  public static func normalizeBaseURL(_ raw: String) -> String? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    if !s.contains("://") { s = "http://" + s }
    while s.hasSuffix("/") { s.removeLast() }
    for suffix in ["/v1/health", "/v1/voice", "/v1"] where s.lowercased().hasSuffix(suffix) {
      s.removeLast(suffix.count)
      break
    }
    while s.hasSuffix("/") { s.removeLast() }
    guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
    return s
  }

  /// LAN first, then Tailscale. Duplicates and invalid entries are dropped.
  public static func endpoints(lanURL: String, tailscaleURL: String) -> [Endpoint] {
    var out: [Endpoint] = []
    if let lan = normalizeBaseURL(lanURL) {
      out.append(Endpoint(kind: .lan, baseURL: lan, healthTimeout: lanHealthTimeout))
    }
    if let ts = normalizeBaseURL(tailscaleURL), !out.contains(where: { $0.baseURL == ts }) {
      out.append(Endpoint(kind: .tailscale, baseURL: ts, healthTimeout: tailscaleHealthTimeout))
    }
    return out
  }

  /// Probe order: a recently working cached base URL first (if still configured), then LAN, then Tailscale.
  public static func probeOrder(
    endpoints: [Endpoint], cachedBaseURL: String?, cachedAt: Date?, now: Date = Date()
  ) -> [Endpoint] {
    guard let cached = cachedBaseURL, let at = cachedAt,
          now.timeIntervalSince(at) >= 0, now.timeIntervalSince(at) < cacheLifetime,
          let hit = endpoints.first(where: { $0.baseURL == cached }) else { return endpoints }
    return [hit] + endpoints.filter { $0.baseURL != cached }
  }

  /// Bridge is usable when the toggle is on and at least one valid URL is configured.
  /// `enabledSetting` nil means the user never touched the toggle: on when a URL exists.
  public static func isActive(enabledSetting: Bool?, lanURL: String, tailscaleURL: String) -> Bool {
    let configured = !endpoints(lanURL: lanURL, tailscaleURL: tailscaleURL).isEmpty
    return configured && (enabledSetting ?? true)
  }

  public static func url(base: String, path: String) -> URL? {
    URL(string: base + path)
  }

  /// Headers for `GET /v1/health`. Bearer only when a token is saved.
  public static func healthHeaders(bearerToken: String?) -> [String: String] {
    var h = ["Accept": "application/json"]
    let t = (bearerToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !t.isEmpty { h["Authorization"] = "Bearer \(t)" }
    return h
  }

  /// Headers for `POST /v1/voice` (body = 16 kHz mono PCM16 WAV).
  public static func voiceHeaders(bearerToken: String?, source: JarvisAudioSource, pushToTalk: Bool) -> [String: String] {
    var h = healthHeaders(bearerToken: bearerToken)
    h["Content-Type"] = "audio/wav"
    h["X-Jarvis-Source"] = source.rawValue
    h["X-Jarvis-Push-To-Talk"] = pushToTalk ? "true" : "false"
    return h
  }

  // MARK: Responses

  public struct Health: Equatable, Sendable {
    public var ok: Bool
    public var version: String
    public var speakerIDEnrolled: Bool
  }

  public static func decodeHealth(_ data: Data) -> Health? {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    let ok = (obj["ok"] as? Bool) ?? false
    let version: String
    if let s = obj["version"] as? String { version = s }
    else if let n = obj["version"] as? NSNumber { version = n.stringValue }
    else { version = "?" }
    let enrolled = (obj["speaker_id_enrolled"] as? Bool) ?? false
    return Health(ok: ok, version: version, speakerIDEnrolled: enrolled)
  }

  public enum VoiceStatus: String, Sendable {
    case ok, ignoredSpeaker = "ignored_speaker", empty
  }

  public struct VoiceReply: Equatable, Sendable {
    public var status: VoiceStatus
    public var transcript: String
    public var replyText: String
    public var language: String?
    public var speakerSimilarity: Double?
    public var audioWAV: Data?
    public var audioSampleRate: Int?
  }

  /// What the assistant should do with one Ally exchange.
  public enum Outcome: Equatable, Sendable {
    /// Play `audioWAV` if present, otherwise speak `replyText`.
    case speak(VoiceReply)
    /// Speaker verification rejected the voice: stay quiet, do NOT fall back to Grok.
    case ignoredSpeaker
    /// Nothing usable was heard: stay quiet and go back to listening.
    case empty
    /// Ally unreachable / timed out / HTTP error / bad body: use the built-in Grok loop.
    case fallback(String)
  }

  public static func decodeVoice(_ data: Data) -> VoiceReply? {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let raw = (obj["status"] as? String)?.lowercased(),
          let status = VoiceStatus(rawValue: raw) else { return nil }
    var wav: Data?
    if let b64 = obj["audio_wav_base64"] as? String, !b64.isEmpty,
       let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), isWAV(decoded) {
      wav = decoded
    }
    let similarity: Double?
    if let d = obj["speaker_similarity"] as? Double { similarity = d }
    else if let n = obj["speaker_similarity"] as? NSNumber { similarity = n.doubleValue }
    else { similarity = nil }
    let rate = (obj["audio_sample_rate"] as? NSNumber)?.intValue
    return VoiceReply(
      status: status,
      transcript: (obj["transcript"] as? String) ?? "",
      replyText: (obj["reply_text"] as? String) ?? "",
      language: obj["language"] as? String,
      speakerSimilarity: similarity,
      audioWAV: wav,
      audioSampleRate: rate
    )
  }

  /// Maps an HTTP result (or transport failure) to what the assistant does next.
  public static func outcome(httpStatus: Int?, body: Data?, transportError: String?) -> Outcome {
    if let transportError { return .fallback(transportError) }
    guard let httpStatus else { return .fallback("no response") }
    guard httpStatus == 200 else { return .fallback("HTTP \(httpStatus)") }
    guard let body, let reply = decodeVoice(body) else { return .fallback("unreadable reply") }
    switch reply.status {
    case .ignoredSpeaker: return .ignoredSpeaker
    case .empty: return .empty
    case .ok:
      if reply.audioWAV == nil && reply.replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return .empty
      }
      return .speak(reply)
    }
  }

  public static func isWAV(_ data: Data) -> Bool {
    guard data.count > 44 else { return false }
    let b = [UInt8](data.prefix(12))
    return Array(b[0..<4]) == Array("RIFF".utf8) && Array(b[8..<12]) == Array("WAVE".utf8)
  }

  // MARK: WAV -> 16 kHz mono PCM16

  /// Converts a PCM16 WAV (any sample rate, mono or stereo) to 16 kHz mono PCM16 WAV, the format the
  /// Ally contract expects. Returns the input unchanged when it is already 16 kHz mono, or nil if it
  /// isn't a PCM16 WAV we understand.
  public static func wav16kMono(_ data: Data) -> Data? {
    guard let parsed = parsePCM16(data) else { return nil }
    if parsed.sampleRate == 16_000 && parsed.channels == 1 { return data }
    var mono = parsed.samples
    if parsed.channels > 1 {
      let ch = parsed.channels
      mono = stride(from: 0, to: parsed.samples.count - ch + 1, by: ch).map { i in
        var sum = 0
        for c in 0..<ch { sum += Int(parsed.samples[i + c]) }
        return Int16(clamping: sum / ch)
      }
    }
    let out = resample(mono, from: parsed.sampleRate, to: 16_000)
    return WaveFile.pcm16(samples: out, sampleRate: 16_000)
  }

  static func resample(_ samples: [Int16], from: Int, to: Int) -> [Int16] {
    guard from > 0, to > 0, from != to, !samples.isEmpty else { return samples }
    let ratio = Double(from) / Double(to)
    let count = max(1, Int((Double(samples.count) / ratio).rounded()))
    var out = [Int16]()
    out.reserveCapacity(count)
    for i in 0..<count {
      let pos = Double(i) * ratio
      let idx = Int(pos)
      let frac = pos - Double(idx)
      let a = Double(samples[min(idx, samples.count - 1)])
      let b = Double(samples[min(idx + 1, samples.count - 1)])
      out.append(Int16(clamping: Int((a + (b - a) * frac).rounded())))
    }
    return out
  }

  static func parsePCM16(_ data: Data) -> (samples: [Int16], sampleRate: Int, channels: Int)? {
    let b = [UInt8](data)
    guard b.count > 12, Array(b[0..<4]) == Array("RIFF".utf8), Array(b[8..<12]) == Array("WAVE".utf8) else { return nil }
    func u16(_ i: Int) -> Int { Int(b[i]) | (Int(b[i + 1]) << 8) }
    func u32(_ i: Int) -> Int { u16(i) | (u16(i + 2) << 16) }
    var pos = 12
    var format: Int?, channels: Int?, rate: Int?, bits: Int?
    while pos + 8 <= b.count {
      let id = String(decoding: b[pos..<pos + 4], as: UTF8.self)
      let size = u32(pos + 4)
      let body = pos + 8
      if id == "fmt ", body + 16 <= b.count {
        format = u16(body); channels = u16(body + 2); rate = u32(body + 4); bits = u16(body + 14)
      } else if id == "data" {
        guard format == 1, bits == 16, let ch = channels, ch >= 1, let r = rate, r > 0 else { return nil }
        let end = min(b.count, body + size)
        guard end > body else { return nil }
        let n = (end - body) / 2
        var samples = [Int16]()
        samples.reserveCapacity(n)
        for i in 0..<n { samples.append(Int16(bitPattern: UInt16(u16(body + i * 2)))) }
        return (samples, r, ch)
      }
      pos = body + size + (size & 1)
    }
    return nil
  }

  // MARK: Push-to-talk policy

  /// After a Push-to-Talk exchange: resume wake-word listening only when Always-Listening is on.
  public static func resumeWakeAfterPushToTalk(alwaysListening: Bool) -> Bool { alwaysListening }
}
