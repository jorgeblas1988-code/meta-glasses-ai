import MediaPlayer

/// Headset and EarPods center-button / play-pause. iOS delivers this only while the app's audio
/// session is active. AirPods stem presses are not all exposed to third-party apps; play/pause is
/// the event iOS forwards. Glasses double-tap on the phone screen stays in the Conversation Assist card.
enum HeadsetRemote {
  static func install(repeatLast: @escaping () -> Void) {
    let command = MPRemoteCommandCenter.shared().togglePlayPauseCommand
    command.isEnabled = true
    command.removeTarget(nil)
    command.addTarget { _ in
      Task { @MainActor in repeatLast() }
      return .success
    }
    MPRemoteCommandCenter.shared().playCommand.isEnabled = true
    MPRemoteCommandCenter.shared().playCommand.addTarget { _ in
      Task { @MainActor in repeatLast() }
      return .success
    }
  }
}
