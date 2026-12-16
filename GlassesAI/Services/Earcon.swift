import AVFoundation
import AudioToolbox

/// A short, clear two-note "I'm listening" chime. Generated in code (no audio asset) and played through the app's
/// audio session, so it comes out of the glasses when they are the route. Falls back to a system sound.
@MainActor
enum Earcon {
  private static var player: AVAudioPlayer?

  static func playListening() { play(chimeWAV) }

  /// Distinct from the listening chime: three quick rising notes. Played before a JB reply is read aloud.
  static func playReply() { play(replyWAV) }

  /// Quieter two-note cue played before a Conversation Assist whisper. `volume` follows the Settings slider.
  static func playAssist(volume: Float) {
    play(assistWAV, volume: min(max(volume, 0.05), 0.45))
  }

  private static func play(_ wav: Data, volume: Float = 1) {
    do {
      let p = try AVAudioPlayer(data: wav)
      p.volume = volume
      p.prepareToPlay()
      guard p.play() else { throw NSError(domain: "Earcon", code: 1) }
      player = p
    } catch {
      AudioServicesPlaySystemSound(1113)
    }
  }

  /// 16-bit mono 22.05 kHz WAV: 660 Hz then 880 Hz, ~0.26 s total, with short fades to avoid clicks.
  private static let chimeWAV: Data = wav(notes: [(660, 0.11), (880, 0.15)])
  private static let replyWAV: Data = wav(notes: [(523, 0.08), (659, 0.08), (784, 0.08), (1047, 0.16)])
  private static let assistWAV: Data = wav(notes: [(440, 0.06), (554, 0.08)], gain: 0.28)

  private static func wav(notes: [(freq: Double, seconds: Double)], gain: Double = 0.6) -> Data {
    let rate = 22_050.0
    var samples: [Int16] = []
    for note in notes {
      let n = Int(rate * note.seconds)
      for i in 0..<n {
        let t = Double(i) / rate
        let fade = min(1, Double(i) / 220, Double(n - i) / 330)
        let v = sin(2 * .pi * note.freq * t) * gain * fade
        samples.append(Int16(v * Double(Int16.max)))
      }
    }
    func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
    func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    let dataSize = UInt32(samples.count * 2)
    var d = Data()
    d.append(contentsOf: Array("RIFF".utf8)); d.append(contentsOf: le32(36 + dataSize))
    d.append(contentsOf: Array("WAVEfmt ".utf8)); d.append(contentsOf: le32(16))
    d.append(contentsOf: le16(1)); d.append(contentsOf: le16(1))
    d.append(contentsOf: le32(UInt32(rate))); d.append(contentsOf: le32(UInt32(rate) * 2))
    d.append(contentsOf: le16(2)); d.append(contentsOf: le16(16))
    d.append(contentsOf: Array("data".utf8)); d.append(contentsOf: le32(dataSize))
    for s in samples { d.append(contentsOf: le16(UInt16(bitPattern: s))) }
    return d
  }
}
