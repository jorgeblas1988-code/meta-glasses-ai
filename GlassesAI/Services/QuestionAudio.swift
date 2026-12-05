import AVFoundation

/// Thread-safe PCM ring + post-wake capture, written from the audio tap. Produces a 16-bit mono WAV
/// for Grok Speech-to-Text. Keeps ~4 s of pre-roll so "Hey Jarvis" itself is in the clip we send.
final class QuestionAudio: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [Int16] = []
  private var sampleRate = 16_000
  private var afterWake = false
  private let preRoll: TimeInterval = 4

  func reset(sampleRate: Double) {
    lock.lock(); defer { lock.unlock() }
    self.sampleRate = max(8_000, Int(sampleRate.rounded()))
    samples.removeAll(keepingCapacity: true)
    afterWake = false
  }

  /// Keep only the last `preRoll` seconds and mark everything after this as part of the question.
  func markWake() {
    lock.lock(); defer { lock.unlock() }
    afterWake = true
    let keep = Int(Double(sampleRate) * preRoll)
    if samples.count > keep { samples.removeFirst(samples.count - keep) }
  }

  func append(_ buffer: AVAudioPCMBuffer) {
    let converted = Self.monoInt16(buffer)
    guard !converted.isEmpty else { return }
    lock.lock(); defer { lock.unlock() }
    samples.append(contentsOf: converted)
    if !afterWake {
      let keep = Int(Double(sampleRate) * preRoll)
      if samples.count > keep { samples.removeFirst(samples.count - keep) }
    }
  }

  func takeWAV() -> (data: Data, duration: Double)? {
    lock.lock()
    let copy = samples
    let rate = sampleRate
    samples.removeAll(keepingCapacity: true)
    afterWake = false
    lock.unlock()
    guard copy.count >= Int(Double(rate) * GrokTranscription.minDuration) else { return nil }
    let duration = WaveFile.duration(sampleCount: copy.count, sampleRate: rate)
    return (WaveFile.pcm16(samples: copy, sampleRate: rate), duration)
  }

  /// Last `window` seconds of audio as normalized RMS (0...1). Does not consume the buffer.
  func recentRMS(window: TimeInterval = 0.2) -> Double {
    lock.lock()
    let rate = sampleRate
    let n = max(1, Int(Double(rate) * window))
    let slice = Array(samples.suffix(n))
    lock.unlock()
    return SpeechVAD.normalizedRMS(slice)
  }

  /// Copy of the last `maxSeconds` of audio as a WAV, without clearing the ring (so a later
  /// question can still include pre-roll). Nil if the buffer is shorter than Grok's minimum.
  func peekRecentWAV(maxSeconds: TimeInterval) -> (data: Data, duration: Double)? {
    lock.lock()
    let rate = sampleRate
    let n = max(1, Int(Double(rate) * maxSeconds))
    let copy = Array(samples.suffix(n))
    lock.unlock()
    guard copy.count >= Int(Double(rate) * GrokTranscription.minDuration) else { return nil }
    let duration = WaveFile.duration(sampleCount: copy.count, sampleRate: rate)
    return (WaveFile.pcm16(samples: copy, sampleRate: rate), duration)
  }

  private static func monoInt16(_ buffer: AVAudioPCMBuffer) -> [Int16] {
    let n = Int(buffer.frameLength)
    guard n > 0 else { return [] }
    if let ints = buffer.int16ChannelData {
      let ch0 = ints[0]
      if buffer.format.channelCount >= 2 {
        let ch1 = ints[1]
        return (0..<n).map { Int16((Int(ch0[$0]) + Int(ch1[$0])) / 2) }
      }
      return Array(UnsafeBufferPointer(start: ch0, count: n))
    }
    if let floats = buffer.floatChannelData {
      let ch0 = floats[0]
      func q(_ v: Float) -> Int16 {
        let x = max(-1, min(1, v))
        return Int16((x * Float(Int16.max)).rounded())
      }
      if buffer.format.channelCount >= 2 {
        let ch1 = floats[1]
        return (0..<n).map { q((ch0[$0] + ch1[$0]) * 0.5) }
      }
      return (0..<n).map { q(ch0[$0]) }
    }
    return []
  }
}
