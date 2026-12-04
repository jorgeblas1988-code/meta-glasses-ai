import AVFoundation

/// Text-to-speech through AVSpeechSynthesizer. It uses the app's audio session
/// (`usesApplicationAudioSession = true`), so output follows AudioRoute's Bluetooth routing.
@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
  private let synth = AVSpeechSynthesizer()
  private var continuation: CheckedContinuation<Void, Never>?

  override init() {
    super.init()
    synth.delegate = self
    synth.usesApplicationAudioSession = true
  }

  var isSpeaking: Bool { synth.isSpeaking }

  func speak(_ text: String, voiceID: String, rate: Float, localeID: String) async {
    stop()
    let cleaned = TextCleaner.forSpeech(text)
    guard !cleaned.isEmpty else { return }
    let utterance = AVSpeechUtterance(string: cleaned)
    utterance.rate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    utterance.voice = Speaker.voice(id: voiceID, localeID: localeID)
    utterance.preUtteranceDelay = 0.1
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      continuation = c
      synth.speak(utterance)
    }
  }

  func stop() {
    if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    finish()
  }

  private func finish() {
    let c = continuation
    continuation = nil
    c?.resume()
  }

  static func voice(id: String, localeID: String) -> AVSpeechSynthesisVoice? {
    if !id.isEmpty, let v = AVSpeechSynthesisVoice(identifier: id) { return v }
    return AVSpeechSynthesisVoice(language: localeID)
  }

  static func availableVoices(localeID: String) -> [AVSpeechSynthesisVoice] {
    let lang = String(localeID.prefix(2))
    return AVSpeechSynthesisVoice.speechVoices()
      .filter { $0.language.hasPrefix(lang) }
      .sorted { ($0.quality.rawValue, $0.name) > ($1.quality.rawValue, $1.name) }
  }

  // MARK: AVSpeechSynthesizerDelegate
  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    Task { @MainActor in self.finish() }
  }
  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    Task { @MainActor in self.finish() }
  }
}
