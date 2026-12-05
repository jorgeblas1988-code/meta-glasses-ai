import AVFoundation
import Speech
import SwiftUI

/// A short, guided recording session that captures how Apple's recognizer spells
/// the user's custom wake phrase over the current mic route (glasses HFP when connected).
@MainActor
final class WakePhraseTrainer: ObservableObject {
  enum Phase: Equatable {
    case idle
    case ready
    case listening
    case heard(String)
    case needMore
    case failed(String)
    case finished
  }

  @Published var phase: Phase = .idle
  @Published var liveTranscript = ""
  @Published var takes: [String] = []
  @Published var routeSummary = ""
  @Published var prompt = ""

  let phrase: String
  let minTakes = 3
  let maxTakes = 5
  private let requireOnDevice: Bool
  private let allowPhoneFallback: Bool

  private let engine = AVAudioEngine()
  private var recognizer: SFSpeechRecognizer?
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var lastChange = Date()
  private var monitor: Task<Void, Never>?
  private var generation = 0

  init(phrase: String, requireOnDevice: Bool, allowPhoneFallback: Bool) {
    self.phrase = phrase
    self.requireOnDevice = requireOnDevice
    self.allowPhoneFallback = allowPhoneFallback
    refreshPrompt()
  }

  var distinctNames: [String] {
    var seen = Set<String>()
    var out: [String] = []
    for n in takes {
      let k = WakeWordMatcher.normalize(n)
      if seen.insert(k).inserted { out.append(n) }
    }
    return out
  }

  var canFinish: Bool { distinctNames.count >= 1 && takes.count >= minTakes }
  var canAddMore: Bool { takes.count < maxTakes }

  func prepare() {
    phase = .ready
    refreshPrompt()
  }

  func startAttempt() async {
    stopEngine()
    liveTranscript = ""
    do {
      try await WakeWordListener.requestPermissions()
      let snap = try AudioRoute.configure(allowPhoneFallback: allowPhoneFallback)
      routeSummary = snap.summary
      let localeID = WakeDetection.wakeLocaleID(settingsLocaleID: Defaults.localeID)
      guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeID)), rec.isAvailable else {
        phase = .failed("Speech recognition isn't available right now.")
        return
      }
      recognizer = rec
      try startEngineAndTask(rec)
      phase = .listening
      refreshPrompt()
      startMonitor()
    } catch {
      phase = .failed(error.localizedDescription)
    }
  }

  func finish() {
    stopEngine()
    phase = .finished
  }

  func cancel() {
    stopEngine()
    phase = .idle
  }

  private func refreshPrompt() {
    let n = takes.count
    if n >= maxTakes {
      prompt = "Got \(n) takes. You can save these names."
    } else if n == 0 {
      prompt = "Say “\(phrase)” clearly, then pause."
    } else if n < minTakes {
      prompt = "Heard “\(takes.last ?? "")”. Say “\(phrase)” again (\(n + 1) of \(minTakes))."
    } else {
      prompt = "Heard “\(takes.last ?? "")”. Optional: say it again, or save (\(n) of \(maxTakes))."
    }
  }

  private func startEngineAndTask(_ rec: SFSpeechRecognizer) throws {
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw WakeWordListener.ListenerError.noAudioInput
    }
    input.removeTap(onBus: 0)
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    req.taskHint = .search
    req.addsPunctuation = false
    req.contextualStrings = WakeVariants.contextualStrings(for: phrase, learnedNames: takes)
    if requireOnDevice && rec.supportsOnDeviceRecognition {
      req.requiresOnDeviceRecognition = true
    }
    request = req
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak req] buffer, _ in
      req?.append(buffer)
    }
    engine.prepare()
    try engine.start()
    generation += 1
    let gen = generation
    lastChange = Date()
    task = rec.recognitionTask(with: req) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString ?? ""
      let isFinal = result?.isFinal ?? false
      let failed = error != nil
      Task { @MainActor [weak self] in
        self?.handle(text: text, isFinal: isFinal, failed: failed, generation: gen)
      }
    }
  }

  private func handle(text: String, isFinal: Bool, failed: Bool, generation gen: Int) {
    guard gen == generation, phase == .listening else { return }
    if !text.isEmpty {
      liveTranscript = text
      lastChange = Date()
    }
    if isFinal || failed {
      acceptIfPossible(text)
    }
  }

  private func startMonitor() {
    monitor?.cancel()
    monitor = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 150_000_000)
        self?.tick()
      }
    }
  }

  private func tick() {
    guard phase == .listening else { return }
    // After the user speaks and goes quiet, take the transcript.
    if !liveTranscript.isEmpty, Date().timeIntervalSince(lastChange) >= 1.2 {
      acceptIfPossible(liveTranscript)
    }
  }

  private func acceptIfPossible(_ text: String) {
    guard phase == .listening else { return }
    stopEngine()
    if let name = WakeAliasBank.namePart(in: text, configured: phrase) {
      takes.append(name)
      phase = .heard(name)
      refreshPrompt()
      if takes.count >= maxTakes {
        phase = .finished
      }
    } else {
      let heard = text.trimmingCharacters(in: .whitespacesAndNewlines)
      phase = .failed(heard.isEmpty
        ? "I didn’t catch a name after “Hey”. Say “\(phrase)”, then pause."
        : "I heard “\(heard)” — say “\(phrase)” so I can learn the name part.")
      refreshPrompt()
    }
  }

  private func stopEngine() {
    monitor?.cancel()
    monitor = nil
    generation += 1
    task?.cancel()
    task = nil
    request?.endAudio()
    request = nil
    if engine.isRunning { engine.stop() }
    engine.inputNode.removeTap(onBus: 0)
  }
}
