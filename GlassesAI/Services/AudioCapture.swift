import AVFoundation

/// The only AVAudioEngine in the app. Conversation Assist, enrollment, and Meeting Transcript
/// take turns on it. Engine work runs on one queue so the main thread can paint "Starting…"
/// and so a tap is never installed twice or with a 0 Hz format.
final class AudioCapture: @unchecked Sendable {
  static let shared = AudioCapture()

  private let queue = DispatchQueue(label: "glassesai.audio-capture")
  private var engine = AVAudioEngine()
  private var tapInstalled = false
  private var running = false
  private(set) var owner: CaptureOwner = .idle
  private let callbacks = AudioTapSink()
  private let state = NSLock()

  var isRunning: Bool {
    state.lock()
    defer { state.unlock() }
    return running
  }

  func forceReset() {
    queue.sync { self.resetOnQueue() }
  }

  func stop(owner: CaptureOwner) {
    queue.sync {
      guard self.owner == owner else { return }
      self.resetOnQueue()
    }
  }

  func start(
    owner: CaptureOwner,
    allowPhone: Bool,
    preferred: PreferredAudioDevice,
    exclusive: Bool = false,
    onPCM: @escaping @Sendable ([Float], Double) -> Void,
    onSpeech: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
    log: @escaping @Sendable (String) -> Void
  ) async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      queue.async {
        do {
          try self.startOnQueue(
            owner: owner,
            allowPhone: allowPhone,
            preferred: preferred,
            exclusive: exclusive,
            onPCM: onPCM,
            onSpeech: onSpeech,
            log: log
          )
          cont.resume()
        } catch {
          cont.resume(throwing: error)
        }
      }
    }
  }

  private func startOnQueue(
    owner: CaptureOwner,
    allowPhone: Bool,
    preferred: PreferredAudioDevice,
    exclusive: Bool,
    onPCM: @escaping @Sendable ([Float], Double) -> Void,
    onSpeech: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
    log: @escaping @Sendable (String) -> Void
  ) throws {
    if self.owner != .idle && self.owner != owner {
      resetOnQueue()
    } else {
      stopEngineOnQueue()
    }
    callbacks.set(onPCM: onPCM, onSpeech: onSpeech)
    let snap: AudioRoute.Snapshot
    if exclusive {
      snap = try AudioRoute.configureForMeeting(allowPhoneFallback: allowPhone, preferred: preferred)
      log("Meeting audio session is exclusive. Other playback is paused.")
    } else {
      snap = try AudioRoute.configureResilient(allowPhoneFallback: allowPhone, preferred: preferred, log: log)
    }
    log("Route \(snap.summary)")
    try installWhenReady(log: log)
    self.owner = owner
  }

  /// Session is already active. Never installs a tap at 0 Hz, and never installs a second tap.
  private func installWhenReady(log: @escaping @Sendable (String) -> Void) throws {
    let waits: [TimeInterval] = [0, 0.2, 0.4, 0.7, 1.0, 1.0]
    var lastFormat = "none"
    for wait in waits {
      if wait > 0 { Thread.sleep(forTimeInterval: wait) }
      stopEngineOnQueue()
      let input = engine.inputNode
      let output = input.outputFormat(forBus: 0)
      lastFormat = "\(output.sampleRate) Hz, \(output.channelCount) ch"
      switch CaptureTap.plan(
        outputSampleRate: output.sampleRate,
        outputChannels: Int(output.channelCount),
        tapInstalled: tapInstalled
      ) {
      case .wait:
        log("Waiting for a microphone format (saw \(lastFormat))")
        continue
      case .removeExisting:
        removeTapOnQueue()
        continue
      case .install:
        do {
          let sink = callbacks
          let format = output
          input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return }
            let rate = buffer.format.sampleRate
            sink.emit(floats: AudioCapture.floats(from: buffer), rate: rate, buffer: buffer)
          }
          tapInstalled = true
          engine.prepare()
          try engine.start()
          setRunning(true)
          log("Microphone tap \(lastFormat)")
          return
        } catch {
          let ns = error as NSError
          log(AudioStartup.debugLine(domain: ns.domain, code: ns.code, description: ns.localizedDescription))
          stopEngineOnQueue()
        }
      }
    }
    log("Microphone format never became valid (last \(lastFormat))")
    throw AudioCaptureError.microphoneFormat
  }

  private func resetOnQueue() {
    stopEngineOnQueue()
    owner = .idle
    callbacks.clear()
  }

  private func stopEngineOnQueue() {
    removeTapOnQueue()
    if engine.isRunning { engine.stop() }
    engine.reset()
    tapInstalled = false
    setRunning(false)
  }

  private func removeTapOnQueue() {
    guard tapInstalled else { return }
    engine.inputNode.removeTap(onBus: 0)
    tapInstalled = false
  }

  private func setRunning(_ value: Bool) {
    state.lock()
    running = value
    state.unlock()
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
    "The microphone format wasn't ready. Tap Start meeting again."
  }
}
