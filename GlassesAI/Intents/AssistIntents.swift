import AppIntents

enum AssistCommand {
  case start, stop, repeatLast
}

@MainActor
enum AssistCommandBus {
  static var handle: ((AssistCommand) -> Void)?

  static func send(_ command: AssistCommand) {
    handle?(command)
  }
}

struct StartConversationAssistIntent: AppIntent {
  static var title: LocalizedStringResource = "Start conversation assist"
  static var description = IntentDescription("Start Conversation Assist. It does not use the wake word.")
  static var openAppWhenRun = true

  func perform() async throws -> some IntentResult {
    await MainActor.run { AssistCommandBus.send(.start) }
    return .result()
  }
}

struct StopConversationAssistIntent: AppIntent {
  static var title: LocalizedStringResource = "Stop conversation assist"
  static var description = IntentDescription("Stop Conversation Assist and clear the live transcript.")
  static var openAppWhenRun = true

  func perform() async throws -> some IntentResult {
    await MainActor.run { AssistCommandBus.send(.stop) }
    return .result()
  }
}

struct RepeatConversationAssistIntent: AppIntent {
  static var title: LocalizedStringResource = "Repeat last answer"
  static var description = IntentDescription("Say the last Conversation Assist answer again.")
  static var openAppWhenRun = true

  func perform() async throws -> some IntentResult {
    await MainActor.run { AssistCommandBus.send(.repeatLast) }
    return .result()
  }
}
