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

  @discardableResult
  static func configure(allowPhoneFallback: Bool, preferred: PreferredAudioDevice = .automatic) throws -> Snapshot {
    let session = AVAudioSession.sharedInstance()
    let glassesHFP = session.availableInputs?.contains(where: { $0.portType == .bluetoothHFP }) ?? false
    try session.setCategory(.playAndRecord, mode: .default, options: options(allowPhoneFallback: allowPhoneFallback, glassesHFPAvailable: glassesHFP))
    try session.setActive(true)
    try session.overrideOutputAudioPort(.none)
    try preferInput(session, preferred: preferred)
    var snap = snapshot()
    if AudioOutputGuard.needsReroute(outputPortType: snap.outputType, glassesConnected: snap.glassesConnected || snap.externalInputActive) {
      snap = try reassert(allowPhoneFallback: allowPhoneFallback, preferred: preferred, reason: "output was the phone speaker")
      snap.reroutedFromSpeaker = true
    }
    if !snap.externalInputActive && !allowPhoneFallback { throw RouteError.glassesMicUnavailable }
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
      glassesInputActive: glassesIn,
      externalInputActive: external,
      glassesConnected: glassesIn || glassesOut || glassesAvailable
    )
  }

  static func deactivate() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
