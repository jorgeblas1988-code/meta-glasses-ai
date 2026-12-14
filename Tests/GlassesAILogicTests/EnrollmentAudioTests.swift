import XCTest
@testable import GlassesAILogic

final class EnrollmentAudioTests: XCTestCase {
  func testHFPRateSineEnrolls() {
    let rate = 8_000.0
    XCTAssertLessThan(PitchEstimate.correlationFloor(sampleRate: rate), PitchEstimate.correlationFloor(sampleRate: 48_000))
    var session = EnrollmentSession()
    var phase = EnrollmentSession.Phase.collecting(voiced: 0, fraction: 0)
    var t = 0.0
    while t < 6 {
      let samples = (0..<2_400).map { i in
        Float(sin(2 * Double.pi * 140 * (t * rate + Double(i)) / rate) * 0.35)
      }
      let hz = PitchEstimate.fundamentalHz(samples: samples, sampleRate: rate)
      phase = session.advance(dt: Double(samples.count) / rate, rms: 0.2, pitchHz: hz)
      t += Double(samples.count) / rate
      if case .success = phase { break }
    }
    guard case .success(let profile) = phase else {
      XCTFail("expected a profile, got \(phase)")
      return
    }
    XCTAssertEqual(profile.meanPitchHz, 140, accuracy: 12)
    XCTAssertGreaterThanOrEqual(profile.sampleCount, 2)
  }

  func testEnrollmentWhileAssistIsActiveResumesAssist() {
    var handoff = CaptureHandoff(owner: .assist)
    handoff.beginEnrollment()
    XCTAssertEqual(handoff.owner, .enrollment)
    XCTAssertEqual(handoff.endEnrollment(), .assist)
    XCTAssertEqual(handoff.owner, .assist)
  }

  func testFailureMessagesAreHuman() {
    var quiet = EnrollmentSession()
    var phase = quiet.advance(dt: 20, rms: 0, pitchHz: nil)
    guard case .failed(let quietReason) = phase else {
      XCTFail("expected failure")
      return
    }
    XCTAssertEqual(quietReason, .notEnoughSpeech)
    XCTAssertEqual(quietReason.message, "Not enough speech, try again.")
    XCTAssertFalse(quietReason.message.lowercased().contains("avfaudio"))

    var noisy = EnrollmentSession()
    phase = noisy.advance(dt: 20, rms: 0.2, pitchHz: nil)
    guard case .failed(let noisyReason) = phase else {
      XCTFail("expected noisy failure")
      return
    }
    XCTAssertEqual(noisyReason, .tooNoisy)
    XCTAssertEqual(noisyReason.message, "Too noisy, try again.")
  }

  func testStopStartAndRouteFormatChange() {
    var model = AudioEngineModel()
    XCTAssertEqual(model.start(sampleRate: 48_000, channels: 1), .installed)
    model.stopAndReset()
    XCTAssertFalse(model.tapInstalled)
    XCTAssertFalse(model.running)
    XCTAssertEqual(model.start(sampleRate: 0, channels: 0), .waitForRoute)
    XCTAssertFalse(model.tapInstalled)
    XCTAssertEqual(model.start(sampleRate: 8_000, channels: 1), .installed)
    XCTAssertEqual(model.format.sampleRate, 8_000)
    XCTAssertGreaterThan(model.generation, 1)
    XCTAssertEqual(model.start(sampleRate: 16_000, channels: 1), .installed)
    XCTAssertEqual(model.format.sampleRate, 16_000)
  }

  func testEnrollThenStartLeavesNoTapUntilStart() {
    var handoff = CaptureHandoff(owner: .idle)
    handoff.beginEnrollment()
    var model = AudioEngineModel()
    XCTAssertEqual(model.start(sampleRate: 16_000, channels: 1), .installed)
    model.stopAndReset()
    XCTAssertEqual(handoff.endEnrollment(), .idle)
    XCTAssertFalse(model.tapInstalled)
    XCTAssertEqual(model.start(sampleRate: 8_000, channels: 1), .installed)
  }

  func testParamErrorIsFriendlyAndCorruptProfileIsDropped() {
    let message = AudioStartup.friendlyMessage(domain: "com.apple.coreaudio.avfaudio", code: -50)
    XCTAssertFalse(message.contains("-50"))
    XCTAssertFalse(message.contains("avfaudio"))
    XCTAssertTrue(message.contains("headset"))
    XCTAssertTrue(AudioStartup.attemptNames.contains("clear preferred sample rate, buffer, and channel count"))
    XCTAssertTrue(AudioStartup.attemptNames.contains("playAndRecord default mode only"))
    XCTAssertTrue(AudioStartup.isCorruptProfile(Data("not-json".utf8)))
    XCTAssertFalse(AudioStartup.isCorruptProfile(nil))
    let profile = VoiceProfile(meanPitchHz: 130, pitchSpreadHz: 5, sampleCount: 4)
    let data = try? JSONEncoder().encode(profile)
    XCTAssertFalse(AudioStartup.isCorruptProfile(data))
  }
}
