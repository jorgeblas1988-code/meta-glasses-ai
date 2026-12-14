import AVFoundation

/// The only AVAudioEngine in the app. Conversation Assist, enrollment, and Meeting Transcript
/// take turns on it. Stop always removes the tap and resets the engine so the next start
/// reads a fresh HFP format instead of a stale 48 kHz graph.
@MainActor
final class AudioCapture {
  static let shared = AudioCapture()

  private var engine = AVAudioEngine()
  private var tapInstalled = false
  private(set) var owner: CaptureOwner = .idle
  private let callbacks = AudioTapSink()

  var isRunning: Bool { engine.isRunning }

  func forceReset() {
    removeTap()
    if engine.isRunning { engine.stop() }
    engine.reset()
    owner = .idle
    callbacks.clear()
  }

  func stop(owner: CaptureOwner) {
    guard self.owner == owner else { return }
    forceReset()
  }

  func start(
    owner: CaptureOwner,
    allowPhone: Bool,
    preferred: PreferredAudioDevice,
    onPCM: @escaping @Sendable ([Float], Double) -> Void,
    onSpeech: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
    log: @escaping (String) -> Void
  ) async throws {
    if self.owner != .idle && self.owner != owner {
      forceReset()
    } else {
      removeTap()
      if engine.isRunning { engine.stop() }
      engine.reset()
    }
    callbacks.set(onPCM: onPCM, onSpeech: onSpeech)
    let snap = try AudioRoute.configureResilient(
      allowPhoneFallback: allowPhone, preferred: preferred, log: { log($0) })
    log("Route \(snap.summary)")
    try await installWhenReady(log: log)
    self.owner = owner
  }

  private func installWhenReady(log: @escaping (String) -> Void) async throws {
    let waits: [UInt64] = [0, 200, 400, 700, 1_000, 1_000]
    var lastFormat = "none"
    for wait in waits {
      if wait > 0 {
        try? await Task.sleep(nanoseconds: wait * 1_000_000)
      }
      engine.reset()
      let input = engine.inputNode
      engine.prepare()
      let hardware = input.inputFormat(forBus: 0)
      let output = input.outputFormat(forBus: 0)
      let chosen = AudioStartup.isUsable(AudioStartup.Format(sampleRate: hardware.sampleRate, channels: Int(hardware.channelCount)))
        ? hardware : output
      lastFormat = "\(chosen.sampleRate) Hz, \(chosen.channelCount) ch"
      guard AudioStartup.isUsable(AudioStartup.Format(sampleRate: chosen.sampleRate, channels: Int(chosen.channelCount))) else {
        log("Waiting for a microphone format (saw \(lastFormat))")
        continue
      }
      do {
        removeTap()
        let sink = callbacks
        // nil uses the node's format. Passing a cached 48 kHz format against 8/16 kHz HFP throws -50.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
          let rate = buffer.format.sampleRate
          let floats = AudioCapture.floats(from: buffer)
          sink.emit(floats: floats, rate: rate, buffer: buffer)
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
        log("Microphone tap \(lastFormat)")
        return
      } catch {
        let ns = error as NSError
        log(AudioStartup.debugLine(domain: ns.domain, code: ns.code, description: ns.localizedDescription))
        removeTap()
        engine.stop()
        engine.reset()
      }
    }
    log("Microphone format never became valid (last \(lastFormat))")
    throw AudioCaptureError.microphoneFormat
  }

  private func removeTap() {
    if tapInstalled {
      engine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
  }

  static func floats(from buffer: AVAudioPCMBuffer) -> [Float] {
    let n = Int(buffer.frameLength)
    guard n > 0 else { return [] }
    if let ch = buffer.floatChannelData {
      return Array(UnsafeBufferPointer(start: ch[0], count: n))
    }
    if let ch = buffer.int16ChannelData {
      let ptr = ch[0]
      return (0..<n).map { Float(ptr[$0]) / Float(Int16.max) }
    }
    return []
  }
}

private final class AudioTapSink: @unchecked Sendable {
  private let lock = NSLock()
  private var onPCM: (@Sendable ([Float], Double) -> Void)?
  private var onSpeech: (@Sendable (AVAudioPCMBuffer) -> Void)?

  func set(onPCM: @escaping @Sendable ([Float], Double) -> Void, onSpeech: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
    lock.lock()
    self.onPCM = onPCM
    self.onSpeech = onSpeech
    lock.unlock()
  }

  func clear() {
    lock.lock()
    onPCM = nil
    onSpeech = nil
    lock.unlock()
  }

  func emit(floats: [Float], rate: Double, buffer: AVAudioPCMBuffer) {
    lock.lock()
    let pcm = onPCM
    let speech = onSpeech
    lock.unlock()
    pcm?(floats, rate)
    speech?(buffer)
  }
}

enum AudioCaptureError: LocalizedError {
  case microphoneFormat
  var errorDescription: String? {
    "The microphone format didn't match the headset. Tap Start to try again, or use Reset audio settings."
  }
}
