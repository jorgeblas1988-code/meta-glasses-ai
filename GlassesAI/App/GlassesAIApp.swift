import MWDATCore
import SwiftUI

@main
struct GlassesAIApp: App {
  @StateObject private var glasses: GlassesManager
  @StateObject private var assistant: AssistantCoordinator
  @StateObject private var assist: ConversationAssistCoordinator

  init() {
    Defaults.registerAll()
    do {
      try Wearables.configure()   // must run once at launch, before touching Wearables.shared
    } catch {
      NSLog("[GlassesAI] Wearables.configure failed: \(error)")
    }
    let g = GlassesManager()
    _glasses = StateObject(wrappedValue: g)
    _assistant = StateObject(wrappedValue: AssistantCoordinator(glasses: g))
    _assist = StateObject(wrappedValue: ConversationAssistCoordinator())
  }

  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(glasses)
        .environmentObject(assistant)
        .environmentObject(assist)
        .onOpenURL { url in glasses.handle(url: url) }   // Meta AI -> app callback (registration / permissions)
        .onChange(of: scenePhase) { _, phase in
          assistant.scenePhaseDidChange(phase)
          assist.scenePhaseDidChange(phase)
        }
    }
  }
}
