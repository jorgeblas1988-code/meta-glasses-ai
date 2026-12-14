import XCTest
@testable import GlassesAILogic

final class MeetingTranscriptTests: XCTestCase {
  private var utc: TimeZone { TimeZone(secondsFromGMT: 0)! }

  private func date(hour: Int, minute: Int) -> Date {
    var parts = DateComponents()
    parts.calendar = Calendar(identifier: .gregorian)
    parts.timeZone = utc
    parts.year = 2026
    parts.month = 6
    parts.day = 1
    parts.hour = hour
    parts.minute = minute
    return parts.date!
  }

  func testZoomThenInPersonStaysOneMeeting() {
    var engine = MeetingEngine()
    let start = date(hour: 9, minute: 0)
    _ = engine.start(title: "Budget", source: .zoom, device: "Zoom", at: start)
    let id = engine.session?.id
    engine.addLine(speaker: "Others", text: "should not record while zoom holds the mic", at: date(hour: 9, minute: 6))
    XCTAssertTrue(engine.session?.segments.last?.lines.isEmpty == true)
    let back = engine.signal(.zoomEnded(resume: .inPerson, device: "Meta glasses"), at: date(hour: 9, minute: 42), timeZone: utc)
    XCTAssertEqual(back, .divider("Switched to in person, 9:42 AM"))
    engine.addLine(speaker: "Me", text: "Same meeting, in the room.", at: date(hour: 9, minute: 43))
    XCTAssertEqual(engine.session?.id, id)
    XCTAssertNil(engine.session?.endedAt)
    XCTAssertEqual(engine.session?.segments.count, 2)
    XCTAssertEqual(engine.session?.segments.first?.source, .zoom)
    XCTAssertEqual(engine.session?.segments.last?.source, .inPerson)
    XCTAssertEqual(engine.session?.segments.last?.lines.count, 1)
    let again = engine.signal(.zoomBegan, at: date(hour: 9, minute: 50), timeZone: utc)
    XCTAssertEqual(again, .divider("Switched to Zoom (paused capture), 9:50 AM"))
    XCTAssertEqual(engine.session?.segments.count, 3)
  }

  func testDeviceChangeIsASourceSwitchNotANewMeeting() {
    var engine = MeetingEngine()
    let start = date(hour: 9, minute: 0)
    _ = engine.start(title: "Site walk", source: .inPerson, device: "Meta glasses", at: start)
    let id = engine.session?.id
    let step = engine.signal(.sourceChanged(.inPerson, device: "AirPods Pro"), at: date(hour: 9, minute: 42), timeZone: utc)
    XCTAssertEqual(step, .divider("Switched to AirPods Pro, 9:42 AM"))
    XCTAssertEqual(engine.session?.id, id)
    XCTAssertEqual(engine.session?.segments.map(\.deviceLabel), ["Meta glasses", "AirPods Pro"])
    XCTAssertEqual(engine.signal(.sourceChanged(.inPerson, device: "AirPods Pro"), at: date(hour: 9, minute: 43), timeZone: utc), .none)
  }

  func testIdlePromptsAndDoesNotEndUntilConfirmed() {
    var engine = MeetingEngine(idleLimit: 30 * 60)
    let start = date(hour: 9, minute: 0)
    _ = engine.start(title: "Standup", source: .inPerson, device: "AirPods", at: start)
    XCTAssertEqual(engine.checkIdle(now: start.addingTimeInterval(29 * 60)), .none)
    XCTAssertEqual(engine.checkIdle(now: start.addingTimeInterval(30 * 60)), .promptToEnd)
    XCTAssertNil(engine.session?.endedAt)
    XCTAssertEqual(engine.checkIdle(now: start.addingTimeInterval(40 * 60)), .none)
    XCTAssertEqual(engine.confirmIdleEnd(at: start.addingTimeInterval(40 * 60)), .ended)
    XCTAssertNotNil(engine.session?.endedAt)
  }

  func testZoomVTTMergesIntoTheZoomTimeRange() {
    var engine = MeetingEngine()
    let start = date(hour: 9, minute: 0)
    _ = engine.start(title: "Budget", source: .inPerson, device: "Meta glasses", at: start)
    _ = engine.signal(.zoomBegan, at: start.addingTimeInterval(60), timeZone: utc)
    _ = engine.signal(.zoomEnded(resume: .inPerson, device: "Meta glasses"), at: start.addingTimeInterval(600), timeZone: utc)
    let vtt = """
    WEBVTT

    00:01:30.000 --> 00:01:34.000
    Jorge: The valve is on station 4.

    00:02:00.000 --> 00:02:05.000
    Alex: I'll order the part.
    """
    let cues = ZoomTranscript.parse(vtt)
    XCTAssertEqual(cues.count, 2)
    XCTAssertEqual(cues[0].offset ?? 0, 90, accuracy: 0.01)
    engine.importZoom(cues, at: start.addingTimeInterval(700), timeZone: utc)
    let zoom = engine.session?.segments.first { $0.source == .zoom }
    XCTAssertEqual(zoom?.lines.map(\.text), ["The valve is on station 4.", "I'll order the part."])
    XCTAssertEqual(zoom?.lines.map(\.speaker), ["Me", "Others"])
    XCTAssertEqual(engine.session?.id, engine.session?.id)
    engine.importZoom(cues, at: start.addingTimeInterval(800), timeZone: utc)
    XCTAssertEqual(zoom?.lines.count, 2)
    let again = engine.session?.segments.first { $0.source == .zoom }
    XCTAssertEqual(again?.lines.count, 2)
  }

  func testPlainZoomTextAndArchiveHaveNoAudio() throws {
    let cues = ZoomTranscript.parse("00:00:05 Alex: Bring the meter.\nJorge: On my way.")
    XCTAssertEqual(cues.count, 2)
    XCTAssertEqual(cues[0].offset ?? 0, 5, accuracy: 0.01)
    XCTAssertNil(cues[1].offset)
    var engine = MeetingEngine()
    _ = engine.start(title: "Call", source: .phoneMic, device: "iPhone microphone", at: date(hour: 10, minute: 0))
    engine.importZoom(cues, at: date(hour: 10, minute: 5), timeZone: utc)
    let data = try MeetingArchive.data([engine.session!])
    XCTAssertFalse(MeetingArchive.looksLikeAudio(data))
    let loaded = try MeetingArchive.sessions(from: data)
    XCTAssertEqual(loaded.first?.title, "Call")
    XCTAssertTrue(loaded.first?.transcriptText().contains("Bring the meter") == true)
  }

  func testNotesSearchAndSpeaker() {
    let notes = MeetingNotes.parse("""
    SUMMARY:
    We agreed to fix station 4.
    ACTIONS:
    - Order the part
    DECISIONS:
    - Shut the valve today
    """)
    XCTAssertTrue(notes.summary.contains("station 4"))
    XCTAssertEqual(notes.actionItems, ["Order the part"])
    XCTAssertEqual(notes.decisions, ["Shut the valve today"])
    let profile = VoiceProfile(meanPitchHz: 140, pitchSpreadHz: 4, sampleCount: 6)
    XCTAssertEqual(MeetingSpeaker.label(pitchHz: 142, profile: profile), "Me")
    XCTAssertEqual(MeetingSpeaker.label(pitchHz: 220, profile: profile), "Others")
    XCTAssertFalse(ZoomCloudTranscript.enabled)
    XCTAssertTrue(ZoomCloudTranscript.status.contains("Import"))
    var session = MeetingSession(title: "Budget", startedAt: date(hour: 9, minute: 0))
    session.segments = [MeetingSegment(source: .inPerson, deviceLabel: "AirPods", startedAt: session.startedAt, lines: [
      MeetingUtterance(speaker: "Others", text: "Where is the valve?", at: session.startedAt)
    ])]
    XCTAssertEqual(MeetingSearch.filter([session], query: "valve").count, 1)
    XCTAssertTrue(MeetingSearch.filter([session], query: "payroll").isEmpty)
    XCTAssertEqual(MeetingSourceMap.source(for: .airPods), .inPerson)
    XCTAssertEqual(MeetingSourceMap.source(for: .builtInMic), .phoneMic)
  }
}

final class AudioDeviceTests: XCTestCase {
  func testClassifiesHeadsets() {
    XCTAssertEqual(AudioDeviceClassifier.classify(portName: "AirPods Pro", portType: "BluetoothHFP").kind, .airPods)
    XCTAssertEqual(AudioDeviceClassifier.classify(portName: "AirPods Max", portType: "BluetoothA2DPOutput").kind, .airPods)
    XCTAssertEqual(AudioDeviceClassifier.classify(portName: "EarPods", portType: "Headphones").kind, .wiredHeadphones)
    XCTAssertEqual(AudioDeviceClassifier.classify(portName: "Ray-Ban Meta", portType: "BluetoothHFP").kind, .metaGlasses)
    XCTAssertEqual(AudioDeviceClassifier.classify(portName: "iPhone Microphone", portType: "MicrophoneBuiltIn").kind, .builtInMic)
    XCTAssertEqual(AudioDeviceClassifier.classify(portName: "Jabra Evolve", portType: "BluetoothHFP").kind, .bluetoothHeadset)
    XCTAssertTrue(AudioDeviceClassifier.matches("AirPods Pro", "BluetoothHFP", preferred: .airPods))
    XCTAssertFalse(AudioDeviceClassifier.matches("AirPods Pro", "BluetoothHFP", preferred: .metaGlasses))
  }

  func testBannerNamesTheActualDevice() {
    let airpods = AudioDeviceLabel(kind: .airPods, name: "AirPods Pro")
    let phone = AudioDeviceLabel(kind: .builtInMic, name: "iPhone Microphone")
    XCTAssertNil(AudioDeviceClassifier.banner(active: airpods, preferred: .automatic, allowPhoneFallback: false))
    let mismatch = AudioDeviceClassifier.banner(active: airpods, preferred: .metaGlasses, allowPhoneFallback: true)
    XCTAssertTrue(mismatch?.contains("AirPods Pro") == true)
    XCTAssertTrue(mismatch?.contains("Meta glasses") == true)
    let builtin = AudioDeviceClassifier.banner(active: phone, preferred: .automatic, allowPhoneFallback: false)
    XCTAssertTrue(builtin?.contains("iPhone Microphone") == true)
    XCTAssertFalse(builtin?.contains("Glasses aren’t") == true)
    XCTAssertNil(AudioDeviceClassifier.banner(active: phone, preferred: .automatic, allowPhoneFallback: true))
  }

  func testPreferredDeviceRoundTrip() {
    let suite = UserDefaults(suiteName: "AudioDevicePrefs")!
    suite.removePersistentDomain(forName: "AudioDevicePrefs")
    let prefs = MeetingPreferences(saveOnDevice: true, idleMinutes: 45, preferredDevice: .airPods)
    XCTAssertEqual(prefs.idleLimit, 45 * 60)
    prefs.save(suite)
    let loaded = MeetingPreferences.load(suite)
    XCTAssertEqual(loaded.preferredDevice, .airPods)
    XCTAssertEqual(loaded.idleMinutes, 45)
    XCTAssertTrue(loaded.saveOnDevice)
    XCTAssertEqual(MeetingPreferences.load(UserDefaults(suiteName: "AudioDevicePrefsEmpty")!).idleMinutes, 30)
  }
}
