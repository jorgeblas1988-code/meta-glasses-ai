import Foundation

/// How a microphone session is brought up. No AVAudioSession calls live here, so the
/// fallback order and the -50 message can be tested without a device.
public enum AudioStartup {
  public struct Format: Equatable, Sendable {
    public var sampleRate: Double
    public var channels: Int
    public init(sampleRate: Double, channels: Int) {
      self.sampleRate = sampleRate
      self.channels = channels
    }
  }

  public static func isUsable(_ format: Format) -> Bool {
    format.sampleRate >= 8_000 && format.channels >= 1
  }
}

/// What the microphone tap is allowed to do. Installing with 0 Hz, or installing a second tap, crashes.
public enum CaptureTap {
  public enum Plan: Equatable, Sendable {
    case wait
    case install(sampleRate: Double, channels: Int)
    case removeExisting
  }

  public static func plan(outputSampleRate: Double, outputChannels: Int, tapInstalled: Bool) -> Plan {
    if tapInstalled { return .removeExisting }
    guard AudioStartup.isUsable(AudioStartup.Format(sampleRate: outputSampleRate, channels: outputChannels)) else {
      return .wait
    }
    return .install(sampleRate: outputSampleRate, channels: outputChannels)
  }
}

public extension AudioStartup {

  /// Tried in order. Later steps drop the pieces that throw -50 on Bluetooth HFP.
  public static let attemptNames: [String] = [
    "clear preferred sample rate, buffer, and channel count",
    "playAndRecord + Bluetooth HFP + preferred input",
    "playAndRecord + Bluetooth HFP, no preferred input",
    "playAndRecord default mode only",
  ]

  public static func debugLine(domain: String, code: Int, description: String) -> String {
    "Audio call failed: \(domain) \(code) \(description)"
  }

  public static func friendlyMessage(domain: String, code: Int) -> String {
    if code == -50 {
      return "The microphone format didn't match the headset. Tap Start to try again, or use Reset audio settings."
    }
    if domain.contains("avfaudio") {
      return "The microphone didn't start. Tap Start to try again, or use Reset audio settings."
    }
    return "Couldn't start the microphone. Tap Start to try again."
  }

  /// True when saved profile bytes are not a voice profile. Callers delete that data.
  public static func isCorruptProfile(_ data: Data?) -> Bool {
    guard let data, !data.isEmpty else { return false }
    return (try? JSONDecoder().decode(VoiceProfile.self, from: data)) == nil
  }
}

public enum CaptureOwner: Equatable, Sendable {
  case idle
  case assist
  case meeting
  case enrollment
}

/// Enrollment borrows the one shared mic. When it finishes, capture goes back to whoever had it.
public struct CaptureHandoff: Equatable, Sendable {
  public var owner: CaptureOwner
  public var resume: CaptureOwner

  public init(owner: CaptureOwner = .idle, resume: CaptureOwner = .idle) {
    self.owner = owner
    self.resume = resume
  }

  public mutating func beginEnrollment() {
    resume = (owner == .assist || owner == .meeting) ? owner : .idle
    owner = .enrollment
  }

  public mutating func endEnrollment() -> CaptureOwner {
    let back = resume
    owner = back
    resume = .idle
    return back
  }
}

/// Stop always clears the tap. Start refuses a 0 Hz format instead of installing it.
public struct AudioEngineModel: Equatable, Sendable {
  public var tapInstalled = false
  public var running = false
  public var generation = 0
  public var format = AudioStartup.Format(sampleRate: 0, channels: 0)

  public init() {}

  public mutating func stopAndReset() {
    tapInstalled = false
    running = false
    generation += 1
    format = AudioStartup.Format(sampleRate: 0, channels: 0)
  }

  public mutating func start(sampleRate: Double, channels: Int) -> AudioStartOutcome {
    stopAndReset()
    let format = AudioStartup.Format(sampleRate: sampleRate, channels: channels)
    guard AudioStartup.isUsable(format) else { return .waitForRoute }
    tapInstalled = true
    running = true
    self.format = format
    return .installed
  }
}

public enum AudioStartOutcome: Equatable, Sendable {
  case installed
  case waitForRoute
  case rejected(String)
}

public enum EnrollmentFailure: Equatable, Sendable {
  case notEnoughSpeech
  case tooNoisy
  case noMicrophone

  public var message: String {
    switch self {
    case .notEnoughSpeech: return "Not enough speech, try again."
    case .tooNoisy: return "Too noisy, try again."
    case .noMicrophone: return "No microphone is available. Check the headset connection and try again."
    }
  }
}

/// Collects pitch while the person is actually speaking. Pauses do not have to be voiced.
public struct EnrollmentSession: Equatable, Sendable {
  public private(set) var voiced: TimeInterval = 0
  public private(set) var elapsed: TimeInterval = 0
  public private(set) var pitches: [Double] = []
  private var noisy: TimeInterval = 0

  public init() {}

  public enum Phase: Equatable, Sendable {
    case collecting(voiced: TimeInterval, fraction: Double)
    case success(VoiceProfile)
    case failed(EnrollmentFailure)
  }

  public var fraction: Double { min(1, voiced / EnrollmentCue.minVoiced) }

  public mutating func advance(dt: TimeInterval, rms: Double, pitchHz: Double?) -> Phase {
    let step = max(0, dt)
    elapsed += step
    if rms < ConversationAssistTiming.silenceRMS {
      // Quiet. The clock still runs; voiced time does not.
    } else if let hz = pitchHz, (70...320).contains(hz) {
      voiced += step
      pitches.append(hz)
    } else {
      noisy += step
    }
    if voiced >= EnrollmentCue.minVoiced, let profile = PitchEstimate.profile(from: pitches) {
      return .success(profile)
    }
    if elapsed >= EnrollmentCue.maxElapsed {
      if noisy > voiced && pitches.count < 2 { return .failed(.tooNoisy) }
      return .failed(.notEnoughSpeech)
    }
    return .collecting(voiced: voiced, fraction: fraction)
  }
}
