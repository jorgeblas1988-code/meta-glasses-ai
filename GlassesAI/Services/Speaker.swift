import AVFoundation

/// Text-to-speech. Prefers xAI Grok voices (Ara, Eve, Rex, Sal, Leo) when that engine is
/// selected and an xAI API key is saved; otherwise — or on timeout, network error, or a
/// non-200 — uses AVSpeechSynthesizer. Both paths use the app audio session
/// (`usesApplicationAudioSession` / AVAudioPlayer) so output follows AudioRoute's Bluetooth HFP
/// routing to the glasses, including while the mic session is active.
@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
  private let synth = AVSpeechSynthesizer()
  private var player: AVAudioPlayer?
  private var continuation: CheckedContinuation<Void, Never>?
  private var cancelled = false

  override init() {
    super.init()
    synth.delegate = self
    synth.usesApplicationAudioSession = true
  }

  var isSpeaking: Bool { synth.isSpeaking || (player?.isPlaying ?? false) }

  /// `languageCode` is the detected language of `text` ("en", "es"); nil means use the Language setting.
  func speak(_ text: String, settings: AppSettings, xaiAPIKey: String?, languageCode: String? = nil) async {
    stop()
    cancelled = false
    let cleaned = TextCleaner.forSpeech(text)
    guard !cleaned.isEmpty else { return }

    let lang = languageCode ?? ListeningLanguage.languageCode(of: ListeningLanguage.primaryLocaleID(for: settings.localeID))
    let key = xaiAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if settings.voiceEngine == .grok && !key.isEmpty {
      let played = await speakWithGrok(cleaned, settings: settings, apiKey: key, language: lang)
      if cancelled || Task.isCancelled { return }
      if played { return }
    }
    if cancelled || Task.isCancelled { return }
    let phoneLocale = ReplyLanguage.speechLocaleID(forLanguage: lang, preferredLocaleID: settings.localeID)
    await speakWithIPhone(cleaned, voiceID: settings.voiceID, rate: settings.speechRate, localeID: phoneLocale)
  }

  /// Plays a WAV reply returned by Jarvis on the Ally (already routed by AudioRoute.prepareForPlayback).
  /// Returns false if the data can't be played, so the caller can speak the reply text instead.
  func playWAV(_ data: Data) async -> Bool {
    stop()
    cancelled = false
    guard data.count > 44 else { return false }
    var started = false
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      continuation = c
      do {
        let p = try AVAudioPlayer(data: data)
        p.delegate = self
        p.prepareToPlay()
        player = p
        if p.play() {
          started = true
        } else {
          player = nil
          finish()
        }
      } catch {
        player = nil
        finish()
      }
    }
    return started && !cancelled
  }

  func stop() {
    cancelled = true
    if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    if let player, player.isPlaying { player.stop() }
    self.player = nil
    finish()
  }

  // MARK: - Grok TTS

  /// Returns true if Grok audio was used (played to the end, stopped by the user, or a later
  /// chunk failed after some audio already played). Returns false if the first request failed,
  /// so the caller can fall back to the iPhone voice.
  private func speakWithGrok(_ text: String, settings: AppSettings, apiKey: String, language lang: String) async -> Bool {
    let chunks = TextCleaner.chunksForTTS(text)
    guard !chunks.isEmpty else { return true }
    let voice = GrokVoice.resolved(settings.grokVoiceID)
    let speed = GrokTTS.clampedSpeed(settings.grokSpeechSpeed)
    let language = GrokTTS.language(forReplyLanguage: lang, preferredLocaleID: settings.localeID)
    var playedAny = false

    for chunk in chunks {
      if cancelled || Task.isCancelled { return true }
      guard let data = await GrokTTS.synthesize(
        text: chunk, voice: voice, speed: speed, language: language, apiKey: apiKey
      ) else {
        return playedAny
      }
      if cancelled || Task.isCancelled { return true }
      await playAudio(data)
      playedAny = true
      if cancelled || Task.isCancelled { return true }
    }
    return true
  }

  private func playAudio(_ data: Data) async {
    if cancelled || Task.isCancelled { return }
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      continuation = c
      do {
        let p = try AVAudioPlayer(data: data)
        p.delegate = self
        p.prepareToPlay()
        player = p
        if !p.play() {
          player = nil
          finish()
        }
      } catch {
        player = nil
        finish()
      }
    }
  }

  // MARK: - iPhone voice

  private func speakWithIPhone(_ text: String, voiceID: String, rate: Float, localeID: String) async {
    if cancelled || Task.isCancelled { return }
    let utterance = AVSpeechUtterance(string: text)
    utterance.rate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    utterance.voice = Speaker.voice(id: voiceID, localeID: localeID)
    utterance.preUtteranceDelay = 0.1
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      continuation = c
      synth.speak(utterance)
    }
  }

  private func finish() {
    let c = continuation
    continuation = nil
    c?.resume()
  }

  /// The chosen voice is only used when it speaks the reply's language; otherwise the system default
  /// voice for that locale (so a Spanish reply is not read by an English voice).
  static func voice(id: String, localeID: String) -> AVSpeechSynthesisVoice? {
    let want = ListeningLanguage.languageCode(of: localeID)
    if !id.isEmpty, let v = AVSpeechSynthesisVoice(identifier: id),
       ListeningLanguage.languageCode(of: v.language) == want { return v }
    return AVSpeechSynthesisVoice(language: localeID) ?? AVSpeechSynthesisVoice(language: String(localeID.prefix(2)))
  }

  static func availableVoices(localeID: String) -> [AVSpeechSynthesisVoice] {
    let lang = ListeningLanguage.languageCode(of: ListeningLanguage.primaryLocaleID(for: localeID))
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

  // MARK: AVAudioPlayerDelegate
  nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    Task { @MainActor in
      if self.player === player { self.player = nil }
      self.finish()
    }
  }
  nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    Task { @MainActor in
      if self.player === player { self.player = nil }
      self.finish()
    }
  }
}
