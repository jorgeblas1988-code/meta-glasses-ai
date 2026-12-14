import ActivityKit
import Foundation

/// Lock-screen status for Conversation Assist. Text only — never audio.
struct AssistAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    var status: String
    var lastAnswer: String
    var source: String = ""
  }

  var startedAt: Date
}
