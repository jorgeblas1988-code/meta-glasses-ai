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
      "The glasses' Bluetooth microphone isn't active. Make sure the glasses are on, worn/unfolded and connected in the Meta AI app (Bluetooth), or enable \"Allow phone mic/speaker fallback\" in Settings for testing."
    }
  }

  struct Snapshot {
    var inputName: String
    var outputName: String
    var inputType: String
    var outputType: String
    var glassesInputActive: Bool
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
  static func configure(allowPhoneFallback: Bool) throws -> Snapshot {
    let session = AVAudioSession.sharedInstance()
    let glassesHFP = session.availableInputs?.contains(where: { $0.portType == .bluetoothHFP }) ?? false
    try session.setCategory(.playAndRecord, mode: .default, options: options(allowPhoneFallback: allowPhoneFallback, glassesHFPAvailable: glassesHFP))
    try session.setActive(true)
    try session.overrideOutputAudioPort(.none)
    try preferGlassesHFP(session)
    var snap = snapshot()
    if AudioOutputGuard.needsReroute(outputPortType: snap.outputType, glassesConnected: snap.glassesConnected) {
      snap = try reassert(allowPhoneFallback: allowPhoneFallback, reason: "output was the phone speaker")
      snap.reroutedFromSpeaker = true
    }
    if !snap.glassesInputActive && !allowPhoneFallback { throw RouteError.glassesMicUnavailable }
    return snap
  }

  /// Call just before a chime or TTS so a camera-stream / category change can't leave us on the phone speaker.
  @discardableResult
  static func prepareForPlayback(allowPhoneFallback: Bool) -> Snapshot {
    (try? reassert(allowPhoneFallback: allowPhoneFallback, reason: "prepare for playback")) ?? snapshot()
  }

  /// Re-apply the HFP input and clear any speaker override. Safe to call after the glasses camera stream stops.
  @discardableResult
  static func reassert(allowPhoneFallback: Bool, reason: String) throws -> Snapshot {
    let session = AVAudioSession.sharedInstance()
    let glassesHFP = session.availableInputs?.contains(where: { $0.portType == .bluetoothHFP }) ?? false
    try session.setCategory(.playAndRecord, mode: .default, options: options(allowPhoneFallback: allowPhoneFallback, glassesHFPAvailable: glassesHFP))
    try session.setActive(true)
    try session.overrideOutputAudioPort(.none)
    try preferGlassesHFP(session)
    var snap = snapshot()
    if AudioOutputGuard.needsReroute(outputPortType: snap.outputType, glassesConnected: snap.glassesConnected) {
      try session.setActive(true)
      try session.overrideOutputAudioPort(.none)
      try preferGlassesHFP(session)
      snap = snapshot()
      snap.reroutedFromSpeaker = true
    }
    _ = reason
    return snap
  }

  private static func preferGlassesHFP(_ session: AVAudioSession) throws {
    if let hfp = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
      try session.setPreferredInput(hfp)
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
    return Snapshot(
      inputName: input.map { "\($0.portName) (\($0.portType.rawValue))" } ?? "none",
      outputName: output.map { "\($0.portName) (\($0.portType.rawValue))" } ?? "none",
      inputType: input?.portType.rawValue ?? "",
      outputType: output?.portType.rawValue ?? "",
      glassesInputActive: glassesIn,
      glassesConnected: glassesIn || glassesOut || glassesAvailable
    )
  }

  static func deactivate() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
