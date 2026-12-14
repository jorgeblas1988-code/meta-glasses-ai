import MWDATCore
import SwiftUI

@main
struct GlassesAIApp: App {
  @StateObject private var glasses: GlassesManager
  @StateObject private var assistant: AssistantCoordinator
  @StateObject private var assist: ConversationAssistCoordinator
  @StateObject private var meeting: MeetingCoordinator

  init() {
    Defaults.registerAll()
    do {
      try Wearables.configure()   // must run once at launch, before touching Wearables.shared
    } catch {
      NSLog("[GlassesAI] Wearables.configure failed: \(error)")
    }
    let g = GlassesManager()
    let assist = ConversationAssistCoordinator()
    let meeting = MeetingCoordinator()
    let assistant = AssistantCoordinator(glasses: g)
    _glasses = StateObject(wrappedValue: g)
    _assistant = StateObject(wrappedValue: assistant)
    _assist = StateObject(wrappedValue: assist)
    _meeting = StateObject(wrappedValue: meeting)
    MeetingRuntime.meeting = meeting
    MeetingRuntime.assistIsRunning = { [weak assist] in assist?.isRunning == true }
    HeadsetRemote.install { [weak assist] in assist?.repeatLast() }
    AssistCommandBus.handle = { [weak assist, weak assistant, weak meeting] command in
      guard let assist else { return }
      switch command {
      case .start:
        if assistant?.state.isRunning == true || assistant?.punchListActive == true {
          assistant?.stop()
        }
        assist.startFromShortcut()
      case .stop:
        if assist.isRunning { assist.stop(reason: "shortcut") }
      case .repeatLast:
        assist.repeatLast()
      case .startMeeting:
        meeting?.start(title: "Meeting")
      case .endMeeting:
        meeting?.end()
      }
    }
  }

  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(glasses)
        .environmentObject(assistant)
        .environmentObject(assist)
        .environmentObject(meeting)
        .onOpenURL { url in
          if assist.handleAssistURL(url) { return }
          glasses.handle(url: url)   // Meta AI -> app callback (registration / permissions)
        }
        .onChange(of: scenePhase) { _, phase in
          assistant.scenePhaseDidChange(phase)
          assist.scenePhaseDidChange(phase)
        }
    }
  }
}
