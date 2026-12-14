import AppIntents

struct AssistShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: StartConversationAssistIntent(),
      phrases: [
        "Start conversation assist with \(.applicationName)",
        "Start \(.applicationName) conversation assist",
      ],
      shortTitle: "Start conversation assist",
      systemImageName: "waveform"
    )
    AppShortcut(
      intent: StopConversationAssistIntent(),
      phrases: ["Stop conversation assist with \(.applicationName)"],
      shortTitle: "Stop conversation assist",
      systemImageName: "stop.circle"
    )
    AppShortcut(
      intent: StartMeetingIntent(),
      phrases: ["Start a meeting with \(.applicationName)"],
      shortTitle: "Start meeting",
      systemImageName: "person.2"
    )
    AppShortcut(
      intent: EndMeetingIntent(),
      phrases: ["End the meeting with \(.applicationName)"],
      shortTitle: "End meeting",
      systemImageName: "stop.circle"
    )
    AppShortcut(
      intent: RepeatConversationAssistIntent(),
      phrases: ["Repeat the last answer with \(.applicationName)"],
      shortTitle: "Repeat last answer",
      systemImageName: "repeat"
    )
  }
}
