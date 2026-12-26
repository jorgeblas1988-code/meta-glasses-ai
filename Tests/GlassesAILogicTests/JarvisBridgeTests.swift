import XCTest
@testable import GlassesAILogic

final class JarvisBridgeTests: XCTestCase {
  func testNormalizeAddsHTTPAndStripsPaths() {
    XCTAssertEqual(JarvisBridge.normalizeBaseURL(" 192.168.1.20:8765 "), "http://192.168.1.20:8765")
    XCTAssertEqual(JarvisBridge.normalizeBaseURL("http://192.168.1.20:8765/"), "http://192.168.1.20:8765")
    XCTAssertEqual(JarvisBridge.normalizeBaseURL("http://ally.tailnet.ts.net:8765/v1/health"), "http://ally.tailnet.ts.net:8765")
    XCTAssertEqual(JarvisBridge.normalizeBaseURL("https://ally.example:8765/v1"), "https://ally.example:8765")
    XCTAssertNil(JarvisBridge.normalizeBaseURL("   "))
    XCTAssertNil(JarvisBridge.normalizeBaseURL("ftp://x"))
  }

  func testEndpointOrderLanThenTailscale() {
    let eps = JarvisBridge.endpoints(lanURL: "192.168.1.20:8765", tailscaleURL: "100.101.102.103:8765")
    XCTAssertEqual(eps.map(\.kind), [.lan, .tailscale])
    XCTAssertEqual(eps[0].healthTimeout, 1.5)
    XCTAssertEqual(eps[1].healthTimeout, 2.0)
    XCTAssertEqual(JarvisBridge.endpoints(lanURL: "", tailscaleURL: "100.64.0.9:8765").map(\.kind), [.tailscale])
    XCTAssertTrue(JarvisBridge.endpoints(lanURL: "", tailscaleURL: "").isEmpty)
    XCTAssertEqual(JarvisBridge.url(base: eps[0].baseURL, path: JarvisBridge.voicePath)?.absoluteString, "http://192.168.1.20:8765/v1/voice")
  }

  func testCachedEndpointProbedFirstUntilStale() {
    let eps = JarvisBridge.endpoints(lanURL: "192.168.1.20:8765", tailscaleURL: "100.101.102.103:8765")
    let now = Date()
    let fresh = JarvisBridge.probeOrder(endpoints: eps, cachedBaseURL: "http://100.101.102.103:8765", cachedAt: now.addingTimeInterval(-10), now: now)
    XCTAssertEqual(fresh.map(\.kind), [.tailscale, .lan])
    let stale = JarvisBridge.probeOrder(endpoints: eps, cachedBaseURL: "http://100.101.102.103:8765", cachedAt: now.addingTimeInterval(-600), now: now)
    XCTAssertEqual(stale.map(\.kind), [.lan, .tailscale])
    let gone = JarvisBridge.probeOrder(endpoints: eps, cachedBaseURL: "http://10.0.0.1:8765", cachedAt: now, now: now)
    XCTAssertEqual(gone.map(\.kind), [.lan, .tailscale])
  }

  func testBridgeActiveDefault() {
    XCTAssertFalse(JarvisBridge.isActive(enabledSetting: nil, lanURL: "", tailscaleURL: ""))
    XCTAssertTrue(JarvisBridge.isActive(enabledSetting: nil, lanURL: "192.168.1.2:8765", tailscaleURL: ""))
    XCTAssertFalse(JarvisBridge.isActive(enabledSetting: false, lanURL: "192.168.1.2:8765", tailscaleURL: ""))
    XCTAssertTrue(JarvisBridge.isActive(enabledSetting: true, lanURL: "", tailscaleURL: "ally.ts.net:8765"))
  }

  func testVoiceHeaders() {
    let h = JarvisBridge.voiceHeaders(bearerToken: " abc ", source: .airpods, pushToTalk: true)
    XCTAssertEqual(h["Authorization"], "Bearer abc")
    XCTAssertEqual(h["Content-Type"], "audio/wav")
    XCTAssertEqual(h["X-Jarvis-Source"], "ios-airpods")
    XCTAssertEqual(h["X-Jarvis-Push-To-Talk"], "true")
    let h2 = JarvisBridge.voiceHeaders(bearerToken: "", source: .glasses, pushToTalk: false)
    XCTAssertNil(h2["Authorization"])
    XCTAssertEqual(h2["X-Jarvis-Source"], "ios-glasses")
    XCTAssertEqual(h2["X-Jarvis-Push-To-Talk"], "false")
    XCTAssertNil(JarvisBridge.healthHeaders(bearerToken: nil)["Authorization"])
  }

  func testHealthDecode() {
    let h = JarvisBridge.decodeHealth(Data(#"{"ok": true, "version": "1", "speaker_id_enrolled": true}"#.utf8))
    XCTAssertEqual(h, JarvisBridge.Health(ok: true, version: "1", speakerIDEnrolled: true))
    XCTAssertNil(JarvisBridge.decodeHealth(Data("nope".utf8)))
  }

  func testOutcomeOKWithAudio() {
    let wav = WaveFile.pcm16(samples: Array(repeating: 100, count: 800), sampleRate: 24_000)
    let b64 = wav.base64EncodedString()
    let json = #"{"status":"ok","transcript":"what time is it","reply_text":"It's noon.","language":"en","speaker_similarity":0.78,"audio_wav_base64":"\#(b64)","audio_sample_rate":24000}"#
    let out = JarvisBridge.outcome(httpStatus: 200, body: Data(json.utf8), transportError: nil)
    guard case .speak(let r) = out else { return XCTFail("expected speak, got \(out)") }
    XCTAssertEqual(r.transcript, "what time is it")
    XCTAssertEqual(r.replyText, "It's noon.")
    XCTAssertEqual(r.speakerSimilarity ?? 0, 0.78, accuracy: 0.0001)
    XCTAssertEqual(r.audioWAV, wav)
    XCTAssertEqual(r.audioSampleRate, 24000)
  }

  func testOutcomeOKTextOnlyAndInvalidAudio() {
    let json = #"{"status":"ok","transcript":"hi","reply_text":"Hello","audio_wav_base64":"AAAA"}"#
    guard case .speak(let r) = JarvisBridge.outcome(httpStatus: 200, body: Data(json.utf8), transportError: nil) else { return XCTFail() }
    XCTAssertNil(r.audioWAV)
    XCTAssertEqual(r.replyText, "Hello")
    let nothing = #"{"status":"ok","transcript":"hi","reply_text":""}"#
    XCTAssertEqual(JarvisBridge.outcome(httpStatus: 200, body: Data(nothing.utf8), transportError: nil), .empty)
  }

  func testIgnoredSpeakerAndEmptyNeverFallBack() {
    XCTAssertEqual(JarvisBridge.outcome(httpStatus: 200, body: Data(#"{"status":"ignored_speaker"}"#.utf8), transportError: nil), .ignoredSpeaker)
    XCTAssertEqual(JarvisBridge.outcome(httpStatus: 200, body: Data(#"{"status":"empty"}"#.utf8), transportError: nil), .empty)
  }

  func testFallbackPolicy() {
    XCTAssertEqual(JarvisBridge.outcome(httpStatus: nil, body: nil, transportError: "timed out"), .fallback("timed out"))
    XCTAssertEqual(JarvisBridge.outcome(httpStatus: 503, body: Data(), transportError: nil), .fallback("HTTP 503"))
    XCTAssertEqual(JarvisBridge.outcome(httpStatus: 401, body: Data(), transportError: nil), .fallback("HTTP 401"))
    XCTAssertEqual(JarvisBridge.outcome(httpStatus: 200, body: Data("garbage".utf8), transportError: nil), .fallback("unreadable reply"))
    XCTAssertEqual(JarvisBridge.outcome(httpStatus: 200, body: Data(#"{"status":"weird"}"#.utf8), transportError: nil), .fallback("unreadable reply"))
  }

  func testSourceClassification() {
    XCTAssertEqual(AudioOutputGuard.jarvisSource(inputName: "Ray-Ban Meta", inputType: "BluetoothHFP"), .glasses)
    XCTAssertEqual(AudioOutputGuard.jarvisSource(inputName: "Oakley Meta HSTN", inputType: "BluetoothHFP"), .glasses)
    XCTAssertEqual(AudioOutputGuard.jarvisSource(inputName: "Jorge's AirPods Pro", inputType: "BluetoothHFP"), .airpods)
    XCTAssertEqual(AudioOutputGuard.jarvisSource(inputName: "Beats Fit Pro", inputType: "BluetoothHFP"), .airpods)
    XCTAssertEqual(AudioOutputGuard.jarvisSource(inputName: "Jabra Elite", inputType: "BluetoothHFP"), .airpods)
    XCTAssertEqual(AudioOutputGuard.jarvisSource(inputName: "iPhone Microphone", inputType: "MicrophoneBuiltIn"), .iphone)
    XCTAssertEqual(AudioOutputGuard.jarvisSource(inputName: "", inputType: "", outputName: "AirPods", outputType: "BluetoothHFP"), .airpods)
    XCTAssertEqual(AudioOutputGuard.jarvisSource(inputName: "iPhone Microphone", inputType: "MicrophoneBuiltIn", outputName: "Speaker", outputType: "Speaker"), .iphone)
    XCTAssertEqual(JarvisAudioSource.iphone.rawValue, "ios-iphone")
  }

  func testWavResampleTo16kMono() {
    let wav48 = WaveFile.pcm16(samples: (0..<4800).map { Int16($0 % 1000) }, sampleRate: 48_000)
    guard let out = JarvisBridge.wav16kMono(wav48), let parsed = JarvisBridge.parsePCM16(out) else { return XCTFail() }
    XCTAssertEqual(parsed.sampleRate, 16_000)
    XCTAssertEqual(parsed.channels, 1)
    XCTAssertEqual(parsed.samples.count, 1600)
    let wav8 = WaveFile.pcm16(samples: Array(repeating: 50, count: 800), sampleRate: 8_000)
    guard let up = JarvisBridge.wav16kMono(wav8), let p2 = JarvisBridge.parsePCM16(up) else { return XCTFail() }
    XCTAssertEqual(p2.sampleRate, 16_000)
    XCTAssertEqual(p2.samples.count, 1600)
    let stereo = WaveFile.pcm16(samples: Array(repeating: 10, count: 3200), sampleRate: 16_000, channels: 2)
    guard let mono = JarvisBridge.wav16kMono(stereo), let p3 = JarvisBridge.parsePCM16(mono) else { return XCTFail() }
    XCTAssertEqual(p3.channels, 1)
    XCTAssertEqual(p3.samples.count, 1600)
    let already = WaveFile.pcm16(samples: [1, 2, 3], sampleRate: 16_000)
    XCTAssertEqual(JarvisBridge.wav16kMono(already), already)
    XCTAssertNil(JarvisBridge.wav16kMono(Data([1, 2, 3])))
  }

  func testPushToTalkResumePolicy() {
    XCTAssertTrue(JarvisBridge.resumeWakeAfterPushToTalk(alwaysListening: true))
    XCTAssertFalse(JarvisBridge.resumeWakeAfterPushToTalk(alwaysListening: false))
  }
}
