import AppIntents

/// "Talk to Jarvis": captures ONE utterance (no wake phrase needed), sends it to Jarvis with
/// X-Jarvis-Push-To-Talk: true, plays the reply, then goes idle unless Always-Listening is on.
/// Works from the Action Button (assign this shortcut), the Shortcuts app, Siri, and Spotlight.
struct TalkToJarvisIntent: AppIntent {
  static var title: LocalizedStringResource = "Talk to Jarvis"
  static var description = IntentDescription("Listen for one question and send it to Jarvis.")
  static var openAppWhenRun: Bool = true

  @MainActor
  func perform() async throws -> some IntentResult {
    JarvisPushToTalkSignal.request()
    return .result()
  }
}

struct GlassesAIShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: TalkToJarvisIntent(),
      phrases: [
        "Talk to Jarvis with \(.applicationName)",
        "Ask Jarvis with \(.applicationName)",
        "\(.applicationName) push to talk",
      ],
      shortTitle: "Talk to Jarvis",
      systemImageName: "mic.fill"
    )
  }
}
