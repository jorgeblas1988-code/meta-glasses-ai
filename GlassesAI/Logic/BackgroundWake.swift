import Foundation

/// Energy-based voice activity helpers for lock-screen / background wake spotting.
/// RMS is normalized to 0...1 (`sqrt(mean(s²)) / 32768`).
public enum SpeechVAD {
  /// Above this, a 16-bit mono frame is treated as speech (glasses HFP is noisy; stay conservative).
  public static let speechRMS: Double = 0.018

  public static func normalizedRMS(_ samples: [Int16]) -> Double {
    guard !samples.isEmpty else { return 0 }
    var sum = 0.0
    for s in samples {
      let x = Double(s)
      sum += x * x
    }
    return sqrt(sum / Double(samples.count)) / Double(Int16.max)
  }

  public static func isSpeech(_ rms: Double, threshold: Double = speechRMS) -> Bool {
    rms >= threshold
  }
}

/// When to ship a short background clip to Grok STT to spot the wake phrase.
/// Caps keep the $0.10/hour cost small: 5 minutes of wake-spot audio a day is about $0.008.
public enum BackgroundWakePolicy {
  public static let minSpeech: TimeInterval = 0.45
  public static let endSilence: TimeInterval = 0.40
  public static let minClip: TimeInterval = 0.6
  public static let maxClip: TimeInterval = 4.0
  public static let cooldown: TimeInterval = 2.5
  /// 5 minutes of wake-spot audio per calendar day (on top of question STT).
  public static let dailyCap: TimeInterval = 5 * 60
  public static let maxClipsPerMinute = 8
  /// How often to write a "still listening in background, last partial …" heartbeat.
  public static let heartbeat: TimeInterval = 10

  /// `nil` means the clip may be sent; otherwise a short reason to skip and (optionally) log.
  public static func skipReason(
    clipDuration: TimeInterval,
    usedToday: TimeInterval,
    clipsInLastMinute: Int,
    lastSent: Date?,
    now: Date = Date()
  ) -> String? {
    if clipDuration < minClip { return "clip too short (\(String(format: "%.2f", clipDuration)) s)" }
    let duration = min(clipDuration, maxClip)
    if usedToday + duration > dailyCap {
      return "daily wake-spot STT cap reached (\(Int(usedToday)) s of \(Int(dailyCap)) s)"
    }
    if clipsInLastMinute >= maxClipsPerMinute {
      return "wake-spot STT rate cap (\(maxClipsPerMinute)/min)"
    }
    if let last = lastSent, now.timeIntervalSince(last) < cooldown {
      return "cooldown"
    }
    return nil
  }
}

/// Local daily cap for background wake-spot STT (seconds of audio sent).
public struct STTBudget: Codable, Equatable, Sendable {
  public var day: String
  public var wakeSpotSeconds: Double

  public init(day: String, wakeSpotSeconds: Double = 0) {
    self.day = day
    self.wakeSpotSeconds = wakeSpotSeconds
  }

  public static func dayKey(_ date: Date = Date(), timeZone: TimeZone = .current) -> String {
    SearchBudget.dayKey(date, timeZone: timeZone)
  }

  public func rolled(to key: String) -> STTBudget { day == key ? self : STTBudget(day: key) }

  public func recording(seconds: Double, on key: String) -> STTBudget {
    var b = rolled(to: key)
    b.wakeSpotSeconds += max(0, seconds)
    return b
  }
}

/// Tiny state machine driven from the listener tick (one RMS sample every ~150 ms).
public struct SpeechBurstTracker: Equatable, Sendable {
  public var speechFor: TimeInterval = 0
  public var silenceAfterSpeech: TimeInterval = 0
  public var collecting = false

  public init() {}

  public enum Step: Equatable, Sendable {
    case idle
    case collecting
    /// Speech lasted long enough and has now gone quiet — take a clip.
    case complete
  }

  public mutating func advance(isSpeech: Bool, dt: TimeInterval) -> Step {
    if isSpeech {
      collecting = true
      speechFor += dt
      silenceAfterSpeech = 0
      if speechFor >= BackgroundWakePolicy.maxClip { return .complete }
      return .collecting
    }
    guard collecting else { return .idle }
    silenceAfterSpeech += dt
    if speechFor >= BackgroundWakePolicy.minSpeech, silenceAfterSpeech >= BackgroundWakePolicy.endSilence {
      return .complete
    }
    // Noise blip: not enough speech, silence returned.
    if speechFor < BackgroundWakePolicy.minSpeech, silenceAfterSpeech >= BackgroundWakePolicy.endSilence {
      speechFor = 0
      silenceAfterSpeech = 0
      collecting = false
      return .idle
    }
    return .collecting
  }

  public mutating func reset() {
    speechFor = 0
    silenceAfterSpeech = 0
    collecting = false
  }
}
