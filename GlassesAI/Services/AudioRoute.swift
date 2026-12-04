import AVFoundation

/// Configures the shared audio session so that
///  * the microphone is the glasses' Bluetooth HFP mic (same technique as Meta's CameraAccess sample)
///  * spoken replies (Grok TTS via AVAudioPlayer, or AVSpeechSynthesizer) come out of the glasses speakers, because with an HFP
///    input active iOS routes output to the same Bluetooth device.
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
    var glassesInputActive: Bool
    var summary: String { "in: \(inputName) • out: \(outputName)" }
  }

  @discardableResult
  static func configure(allowPhoneFallback: Bool) throws -> Snapshot {
    let session = AVAudioSession.sharedInstance()
    // mixWithOthers keeps the session from being killed when another app plays audio; allowBluetoothA2DP lets
    // replies use the better Bluetooth profile whenever iOS offers it. The HFP input is still preferred below.
    var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers]
    if allowPhoneFallback { options.insert(.defaultToSpeaker) }
    try session.setCategory(.playAndRecord, mode: .default, options: options)
    try session.setActive(true)

    if let hfp = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
      try session.setPreferredInput(hfp)
    }
    let snap = snapshot()
    if !snap.glassesInputActive && !allowPhoneFallback { throw RouteError.glassesMicUnavailable }
    return snap
  }

  static func snapshot() -> Snapshot {
    let route = AVAudioSession.sharedInstance().currentRoute
    let input = route.inputs.first
    let output = route.outputs.first
    return Snapshot(
      inputName: input.map { "\($0.portName) (\($0.portType.rawValue))" } ?? "none",
      outputName: output.map { "\($0.portName) (\($0.portType.rawValue))" } ?? "none",
      glassesInputActive: route.inputs.contains { $0.portType == .bluetoothHFP }
    )
  }

  static func deactivate() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
