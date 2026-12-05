import AVFoundation

/// Plays a zero-amplitude looping buffer so iOS treats the session as still
/// "playing and recording" when the phone is locked. Volume is 0 so nothing
/// is heard through the glasses. The engine + `UIBackgroundModes: audio` do
/// the real keep-alive; this is a belt-and-suspenders workaround used by
/// many recording apps.
@MainActor
final class BackgroundAudioKeeper {
  static let shared = BackgroundAudioKeeper()
  private var player: AVAudioPlayer?
  private var started = false

  func start() {
    if player == nil {
      let wav = WaveFile.pcm16(samples: [Int16](repeating: 0, count: 16_000), sampleRate: 16_000)
      player = try? AVAudioPlayer(data: wav)
      player?.numberOfLoops = -1
      player?.volume = 0
      player?.prepareToPlay()
    }
    guard player != nil else { return }
    if player?.isPlaying != true { player?.play() }
    started = player?.isPlaying == true
  }

  func stop() {
    player?.stop()
    started = false
  }

  var isRunning: Bool { player?.isPlaying == true }
}
