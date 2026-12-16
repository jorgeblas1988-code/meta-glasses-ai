import AVFoundation

/// Configures the shared audio session so that
///  * the microphone is the glasses' Bluetooth HFP mic (same technique as Meta's CameraAccess sample)
///  * spoken replies and chimes come out of the glasses speakers (HFP output follows the HFP input)
///
/// v1.1.7: do not request A2DP (it can steal the route and dump output on the phone speaker), never
/// `defaultToSpeaker` while the glasses are connected, never `overrideOutputAudioPort(.speaker)`,
/// and re-assert the HFP route after the camera stream or a category change.
enum AudioRoute {
  enum RouteError: LocalizedError {
    case glassesMicUnavailable
    var errorDescription: String? {
      "No headset microphone is active. Connect Meta glasses, AirPods, wired earphones, or another Bluetooth headset, or turn on phone mic fallback in Settings."
    }
  }

  struct Snapshot {
    var inputName: String
    var outputName: String
    var inputPortName: String
    var outputPortName: String
    var inputType: String
    var outputType: String
    var inputUID: String
    var glassesInputActive: Bool
    var externalInputActive: Bool
    var glassesConnected: Bool
    var reroutedFromSpeaker = false
    var summary: String { "in: \(inputName) • out: \(outputName)" }
    var outputIsPhoneSpeaker: Bool { AudioOutputGuard.isBuiltInSpeaker(portType: outputType) }
  }

  /// Category options used for listening AND playback: HFP + mixWithOthers (so a lock-screen session survives).
  /// A2DP is intentionally omitted — glasses keep the mic on HFP, and A2DP can flip output to the phone.
  private static func options(allowPhoneFallback: Bool, glassesHFPAvailable: Bool) -> AVAudioSession.CategoryOptions {
    var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .mixWithOthers]
    // Built-in speaker only as a last resort when the user allowed it AND the glasses aren't on HFP.
    if allowPhoneFallback && !glassesHFPAvailable { options.insert(.defaultToSpeaker) }
    return options
  }

  /// Drops hardware preferences and preferred input if the first setup throws (often -50 on HFP).
  @discardableResult
  static func configureResilient(
    allowPhoneFallback: Bool,
    preferred: PreferredAudioDevice,
    log: (String) -> Void
  ) throws -> Snapshot {
    clearHardwarePreferences(log: log)
    let attempts: [(String, PreferredAudioDevice, AVAudioSession.CategoryOptions)] = [
      ("playAndRecord + Bluetooth HFP + preferred input", preferred, [.allowBluetoothHFP, .mixWithOthers]),
      ("playAndRecord + Bluetooth HFP, no preferred input", .automatic, [.allowBluetoothHFP, .mixWithOthers]),
      ("playAndRecord default mode only", .automatic, []),
    ]
    var last: Error?
    for attempt in attempts {
      do {
        let snap = try applySession(
          allowPhoneFallback: allowPhoneFallback,
          preferred: attempt.1,
          options: attempt.2,
          applyPreferred: attempt.1 != .automatic,
          requireHeadset: false
        )
        log("Audio session OK: \(attempt.0)")
        return snap
      } catch {
        last = error
        let ns = error as NSError
        log("\(attempt.0) failed: \(AudioStartup.debugLine(domain: ns.domain, code: ns.code, description: ns.localizedDescription))")
      }
    }
    throw last ?? RouteError.glassesMicUnavailable
  }

  /// Never sets a preferred sample rate, buffer, or channel count. Those values stick for this
  /// process and make Bluetooth HFP installTap throw -50.
  static func clearHardwarePreferences(log: (String) -> Void) {
    log(AudioStartup.attemptNames[0])
    let session = AVAudioSession.sharedInstance()
    // Do not call setPreferredSampleRate / setPreferredIOBufferDuration /
    // setPreferredInputNumberOfChannels. 0 and other guesses are -50 on HFP.
    try? session.setPreferredInput(nil)
  }

  @discardableResult
  static func configure(allowPhoneFallback: Bool, preferred: PreferredAudioDevice = .automatic) throws -> Snapshot {
    let session = AVAudioSession.sharedInstance()
    let glassesHFP = session.availableInputs?.contains(where: { $0.portType == .bluetoothHFP }) ?? false
    return try applySession(
      allowPhoneFallback: allowPhoneFallback,
      preferred: preferred,
      options: options(allowPhoneFallback: allowPhoneFallback, glassesHFPAvailable: glassesHFP),
      applyPreferred: true,
      requireHeadset: !allowPhoneFallback
    )
  }

  /// Meeting capture. No `.mixWithOthers` and no `.duckOthers`, so Music, Spotify, and YouTube pause.
  /// The session stays active until the meeting ends; this app does not resume the other audio itself.
  @discardableResult
  static func configureForMeeting(allowPhoneFallback: Bool, preferred: PreferredAudioDevice) throws -> Snapshot {
    clearHardwarePreferences(log: { _ in })
    let attempts: [(String, Bool)] = [
      ("exclusive HFP + preferred input", true),
      ("exclusive HFP, no preferred input", false),
    ]
    var last: Error?
    for attempt in attempts {
      do {
        return try applySession(
          allowPhoneFallback: allowPhoneFallback,
          preferred: preferred,
          options: [.allowBluetoothHFP],
          applyPreferred: attempt.1,
          requireHeadset: false
        )
      } catch {
        last = error
      }
    }
    throw last ?? RouteError.glassesMicUnavailable
  }

  /// Mode is always `.default`. `.voiceChat` and `.measurement` plus A2DP throw -50 on HFP.
  private static func applySession(
    allowPhoneFallback: Bool,
    preferred: PreferredAudioDevice,
    options: AVAudioSession.CategoryOptions,
    applyPreferred: Bool,
    requireHeadset: Bool
  ) throws -> Snapshot {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .default, options: options)
    try session.setActive(true)
    try? session.overrideOutputAudioPort(.none)
    if applyPreferred {
      try preferInput(session, preferred: preferred)
    }
    let snap = snapshot()
    if requireHeadset && !snap.externalInputActive && !allowPhoneFallback {
      throw RouteError.glassesMicUnavailable
    }
    return snap
  }

  /// Call just before a chime or TTS so a camera-stream / category change can't leave us on the phone speaker.
  @discardableResult
  static func prepareForPlayback(allowPhoneFallback: Bool) -> Snapshot {
    (try? reassert(allowPhoneFallback: allowPhoneFallback, preferred: MeetingPreferences.load().preferredDevice, reason: "prepare for playback")) ?? snapshot()
  }

  /// Re-apply the headset input and clear any speaker override. Safe to call after the glasses camera stream stops.
  @discardableResult
  static func reassert(allowPhoneFallback: Bool, preferred: PreferredAudioDevice = .automatic, reason: String) throws -> Snapshot {
    let session = AVAudioSession.sharedInstance()
    let glassesHFP = session.availableInputs?.contains(where: { $0.portType == .bluetoothHFP }) ?? false
    try session.setCategory(.playAndRecord, mode: .default, options: options(allowPhoneFallback: allowPhoneFallback, glassesHFPAvailable: glassesHFP))
    try session.setActive(true)
    try session.overrideOutputAudioPort(.none)
    try preferInput(session, preferred: preferred)
    var snap = snapshot()
    if AudioOutputGuard.needsReroute(outputPortType: snap.outputType, glassesConnected: snap.glassesConnected || snap.externalInputActive) {
      try session.setActive(true)
      try session.overrideOutputAudioPort(.none)
      try preferInput(session, preferred: preferred)
      snap = snapshot()
      snap.reroutedFromSpeaker = true
    }
    _ = reason
    return snap
  }

  private static func preferInput(_ session: AVAudioSession, preferred: PreferredAudioDevice) throws {
    let inputs = session.availableInputs ?? []
    if preferred != .automatic,
       let match = inputs.first(where: { AudioDeviceClassifier.matches($0.portName, $0.portType.rawValue, preferred: preferred) }) {
      try session.setPreferredInput(match)
      return
    }
    if let current = session.currentRoute.inputs.first {
      let kind = AudioDeviceClassifier.classify(portName: current.portName, portType: current.portType.rawValue).kind
      if kind == .airPods || kind == .metaGlasses || kind == .bluetoothHeadset || kind == .wiredHeadphones {
        return
      }
    }
    if let hfp = inputs.first(where: { $0.portType == .bluetoothHFP }) {
      try session.setPreferredInput(hfp)
    } else if let wired = inputs.first(where: { $0.portType == .headphones || $0.portType == .headsetMic }) {
      try session.setPreferredInput(wired)
    }
  }

  static func snapshot() -> Snapshot {
    let session = AVAudioSession.sharedInstance()
    let route = session.currentRoute
    let input = route.inputs.first
    let output = route.outputs.first
    let glassesIn = route.inputs.contains { $0.portType == .bluetoothHFP }
    let glassesOut = route.outputs.contains {
      AudioOutputGuard.isGlassesPort(portName: $0.portName, portType: $0.portType.rawValue)
    }
    let glassesAvailable = session.availableInputs?.contains(where: { $0.portType == .bluetoothHFP }) ?? false
    let inputLabel = AudioDeviceClassifier.classify(portName: input?.portName ?? "", portType: input?.portType.rawValue ?? "")
    let external = inputLabel.kind == .airPods || inputLabel.kind == .metaGlasses
      || inputLabel.kind == .bluetoothHeadset || inputLabel.kind == .wiredHeadphones || glassesIn
    return Snapshot(
      inputName: input.map { "\($0.portName) (\($0.portType.rawValue))" } ?? "none",
      outputName: output.map { "\($0.portName) (\($0.portType.rawValue))" } ?? "none",
      inputPortName: input?.portName ?? "",
      outputPortName: output?.portName ?? "",
      inputType: input?.portType.rawValue ?? "",
      outputType: output?.portType.rawValue ?? "",
      inputUID: input?.uid ?? "",
      glassesInputActive: glassesIn,
      externalInputActive: external,
      glassesConnected: glassesIn || glassesOut || glassesAvailable
    )
  }

  static func deactivate() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
