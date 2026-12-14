import ActivityKit
import SwiftUI
import WidgetKit

struct AssistLiveWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: AssistAttributes.self) { context in
      VStack(alignment: .leading, spacing: 6) {
        Text("Conversation Assist").font(.headline)
        Text(context.state.status).font(.subheadline)
        if !context.state.lastAnswer.isEmpty {
          Text(context.state.lastAnswer).font(.body).lineLimit(3)
        }
        HStack {
          Link("Stop", destination: URL(string: "glassesai://assist/stop")!)
          Link("Repeat", destination: URL(string: "glassesai://assist/repeat")!)
        }
        .font(.subheadline.bold())
      }
      .padding()
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.bottom) {
          Text(context.state.lastAnswer.isEmpty ? context.state.status : context.state.lastAnswer)
            .lineLimit(2)
        }
      } compactLeading: {
        Image(systemName: "waveform")
      } compactTrailing: {
        Text("Assist")
      } minimal: {
        Image(systemName: "waveform")
      }
    }
  }
}

@main
struct AssistWidgetBundle: WidgetBundle {
  var body: some Widget {
    AssistLiveWidget()
  }
}
