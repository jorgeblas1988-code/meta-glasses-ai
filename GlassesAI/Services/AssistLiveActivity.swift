import ActivityKit
import Foundation

/// Updates the lock-screen Live Activity. No-ops when the system has activities turned off.
enum AssistLiveActivity {
  static func start(status: String) {
    guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
    let state = AssistAttributes.ContentState(status: status, lastAnswer: "")
    let attributes = AssistAttributes(startedAt: Date())
    _ = try? Activity.request(attributes: attributes, content: .init(state: state, staleDate: nil), pushType: nil)
  }

  static func update(status: String, lastAnswer: String, source: String = "") {
    let state = AssistAttributes.ContentState(status: status, lastAnswer: String(lastAnswer.prefix(180)), source: source)
    for activity in Activity<AssistAttributes>.activities {
      Task { await activity.update(.init(state: state, staleDate: nil)) }
    }
  }

  static func end() {
    for activity in Activity<AssistAttributes>.activities {
      Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
  }
}
