import MWDATCore
import SwiftUI

struct ContentView: View {
  @EnvironmentObject var glasses: GlassesManager
  @EnvironmentObject var assistant: AssistantCoordinator
  @EnvironmentObject var assist: ConversationAssistCoordinator
  @AppStorage(Keys.provider) private var providerRaw = Defaults.provider
  @State private var showSettings = false
  @State private var showPunchLists = false
  @State private var showAssistHistory = false
  @State private var showAssistDebug = false
  @State private var typedQuestion = ""
  @State private var typedPunch = ""

  private var provider: AIProvider { AIProvider(rawValue: providerRaw) ?? .xai }

  var body: some View {
    TabView {
      home.tabItem { Label("Home", systemImage: "waveform") }
      MeetingView().tabItem { Label("Meeting", systemImage: "person.2") }
    }
  }

  private var home: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          providerCard
          glassesCard
          conversationAssistCard
          punchListCard
          assistantCard
          conversationCard
          jbInboxCard
          testCard
          logCard
        }
        .padding()
      }
      .navigationTitle("Glasses AI")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button { showSettings = true } label: { Image(systemName: "gearshape") }
        }
      }
      .sheet(isPresented: $showSettings, onDismiss: { assist.reloadProfileNote() }) {
        SettingsView().environmentObject(assistant).environmentObject(assist)
      }
      .sheet(isPresented: $showPunchLists) { PunchListsView() }
      .sheet(isPresented: Binding(get: { assistant.shareURL != nil }, set: { if !$0 { assistant.shareURL = nil } })) {
        if let url = assistant.shareURL { ActivityShareView(items: [url]) }
      }
      .alert("Glasses message", isPresented: Binding(get: { glasses.lastError != nil }, set: { _ in })) {
        Button("OK") { glasses.clearError() }
      } message: { Text(glasses.lastError ?? "") }
    }
  }

  // MARK: Cards

  private var providerCard: some View {
    card("AI") {
      Picker("Provider", selection: $providerRaw) {
        ForEach(AIProvider.allCases) { Text($0.displayName).tag($0.rawValue) }
      }
      .pickerStyle(.segmented)
      .disabled(assistant.state.isRunning)
      HStack {
        Image(systemName: KeychainStore.hasValue(account: provider.keychainAccount) ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
          .foregroundStyle(KeychainStore.hasValue(account: provider.keychainAccount) ? .green : .orange)
        Text(KeychainStore.hasValue(account: provider.keychainAccount)
             ? "\(provider.shortName) key saved in Keychain"
             : "No \(provider.shortName) key yet — open Settings (⚙︎)")
          .font(.footnote)
        Spacer()
      }
      if assistant.state.isRunning {
        Text("Stop listening to switch provider.").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  private var glassesCard: some View {
    card("Glasses") {
      row("Meta AI link", glasses.isRegistered ? "Connected" : "\(glasses.registrationState.description)")
      row("Device", glasses.deviceSummaries.isEmpty ? "none seen yet" : glasses.deviceSummaries.joined(separator: "\n"))
      row("Session", glasses.sessionState.description)
      row("Camera stream", "\(glasses.streamState)")
      row("Build", Build.flavorDescription)
      HStack {
        if glasses.isRegistered {
          Button("Camera permission") { Task { await glasses.ensureCameraPermission() } }
          Button("Disconnect", role: .destructive) { glasses.disconnect() }
        } else {
          Button("Connect glasses") { glasses.connect() }.buttonStyle(.borderedProminent)
        }
      }
      .buttonStyle(.bordered)
      if glasses.needsFirmwareUpdate { Button("Update glasses firmware in Meta AI") { glasses.openFirmwareUpdate() } }
      if glasses.needsGlassesAppUpdate { Button("Update DAT app on glasses") { glasses.openGlassesAppUpdate() } }
    }
  }

  private var assistantCard: some View {
    card("Assistant") {
      HStack {
        Circle().fill(statusColor).frame(width: 12, height: 12)
        Text(assistant.statusLabel).font(.headline)
        Spacer()
      }
      if assistant.state.isRunning { LiveTranscriptView(listener: assistant.listener) }
      Button {
        if assist.isRunning { assist.stop(reason: "the assistant was started") }
        assistant.state.isRunning ? assistant.stop() : assistant.start()
      } label: {
        Text(assistant.state.isRunning ? "Stop listening" : "Start listening")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .tint(assistant.state.isRunning ? .red : .blue)
      .controlSize(.large)
      Text(assistantHelp)
        .font(.footnote).foregroundStyle(.secondary)
      if assistant.state == .speaking { Button("Stop talking") { assistant.stopSpeaking() }.buttonStyle(.bordered) }
    }
  }

  private var conversationCard: some View {
    card("Last exchange") {
      if assistant.lastQuestion.isEmpty {
        Text("Nothing yet.").foregroundStyle(.secondary)
      } else {
        Text("You: \(assistant.lastQuestion)").font(.subheadline)
        Text("\(provider.shortName): \(assistant.lastAnswer)").font(.subheadline.bold())
        if let img = assistant.lastImage {
          HStack(alignment: .top, spacing: 10) {
            Image(uiImage: img).resizable().scaledToFit().frame(width: 72, height: 96)
              .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(assistant.lastImageCaption).font(.caption).foregroundStyle(.secondary)
          }
        } else if !assistant.lastImageCaption.isEmpty {
          Text(assistant.lastImageCaption).font(.caption).foregroundStyle(.secondary)
        }
        Button("Forget conversation") { assistant.clearConversation() }.font(.footnote)
      }
    }
  }

  private var testCard: some View {
    card("Test without speaking") {
      TextField("Type a question (photo only if it’s about what you see)", text: $typedQuestion)
        .textFieldStyle(.roundedBorder)
      Button("Ask") { assistant.askTyped(typedQuestion); typedQuestion = "" }
        .buttonStyle(.bordered)
        .disabled(typedQuestion.isEmpty || assistant.state.isRunning && assistant.state != .listening)
    }
  }

  private var logCard: some View {
    card("Log") {
      if assistant.log.isEmpty { Text("—").foregroundStyle(.secondary) }
      ForEach(assistant.log.prefix(30)) { e in
        Text("\(e.time.formatted(date: .omitted, time: .standard))  \(e.text)")
          .font(.caption2).frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  // MARK: Helpers

  private var statusColor: Color {
    if assistant.punchListActive {
      switch assistant.state {
      case .listening: return .green
      case .heardWake: return .yellow
      case .paused: return .gray
      case .failed: return .red
      default: return .orange
      }
    }
    switch assistant.state {
    case .off: return .gray
    case .failed: return .red
    case .listening: return .green
    case .heardWake: return .yellow
    case .paused: return .orange
    default: return .blue
    }
  }

  private var punchListCard: some View {
    card("Punch list") {
      if assistant.punchListActive {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
          HStack {
            Text(Self.elapsed(assistant.punchElapsed)).font(.title2.monospacedDigit().bold())
            Text("elapsed").font(.caption).foregroundStyle(.secondary)
            Spacer()
            let n = assistant.currentList?.items.count ?? 0
            Text(n == 1 ? "1 item" : "\(n) items").font(.headline)
          }
        }
        if let site = assistant.currentList?.site {
          Text("Site: \(site)").font(.subheadline)
        } else {
          Text("No site yet — say “\(AppSettings.load().wakePhrase), site Costco Murrieta” or type it below.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        if let c = assistant.currentList?.currentController {
          Text("Current controller: \(c)").font(.subheadline)
        } else {
          Text("No controller yet — say “controller A” once, then just the stations.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        if let item = assistant.currentList?.items.last {
          Text("Last: \(item.summary)").font(.footnote)
        }
        HStack {
          Button("Undo last") { assistant.undoLastPunchItem() }
            .disabled(assistant.currentList?.items.isEmpty != false)
          Button("Done / Send") { assistant.sendCurrentPunchList() }
          Button("Stop punch list", role: .destructive) { assistant.stopPunchList() }
        }
        .buttonStyle(.bordered)
        HStack {
          TextField("Or type a note", text: $typedPunch)
            .textFieldStyle(.roundedBorder)
          Button("Add") { assistant.askTyped(typedPunch); typedPunch = "" }
            .disabled(typedPunch.isEmpty || assistant.state != .listening && assistant.state.isRunning)
        }
        PunchSiteField { assistant.setPunchSite($0) }
      } else {
        Text("Walk a site hands-free: each note becomes a photo + controller, station and description, saved on this phone. When you are done, send the list to JB or export a zip for later entry into your punch list site.")
          .font(.footnote).foregroundStyle(.secondary)
        Button {
          if assist.isRunning { assist.stop(reason: "a punch list was started") }
          assistant.startPunchList()
        } label: {
          Text("Start punch list").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(.orange)
        .disabled(assistant.state.isRunning && !assistant.punchListActive && assistant.state != .listening)
      }
      Button("Saved lists (\(assistant.lists.count))") { showPunchLists = true }
        .font(.footnote)
    }
  }

  private static func elapsed(_ t: TimeInterval) -> String {
    let s = Int(t.rounded())
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
    return String(format: "%d:%02d", m, sec)
  }

  private func row(_ k: String, _ v: String) -> some View {
    HStack(alignment: .top) {
      Text(k).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
      Text(v).frame(maxWidth: .infinity, alignment: .leading)
    }.font(.footnote)
  }

  private var conversationAssistCard: some View {
    card("Conversation Assist") {
      HStack {
        Circle().fill(assistColor).frame(width: 12, height: 12)
        Text(assist.statusLabel).font(.headline)
        Spacer()
      }
      .onTapGesture(count: 2) { assist.repeatLast() }
      if assist.isRunning, !assist.liveLine.isEmpty {
        Text("“\(assist.liveLine)”").font(.footnote).foregroundStyle(.secondary)
      }
      Button {
        toggleAssist()
      } label: {
        Text(assist.isRunning ? "Stop Conversation Assist" : "Start Conversation Assist")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .tint(assist.isRunning ? .red : .teal)
      .controlSize(.large)
      .disabled(assistant.punchListActive)
      Text("No wake word. This does not start Jarvis. It listens for someone else asking you a question and whispers a short answer in the glasses. Start it before you lock the phone. Double-tap this card to repeat the last answer.")
        .font(.footnote).foregroundStyle(.secondary)
      if assistant.punchListActive {
        Text("Stop the punch list before starting Conversation Assist.")
          .font(.caption).foregroundStyle(.secondary)
      }
      if !assist.routeSummary.isEmpty, assist.isRunning {
        Text(assist.routeSummary).font(.caption2).foregroundStyle(.secondary)
      }
      if let banner = assist.routeBanner, assist.isRunning {
        Text(banner).font(.caption).foregroundStyle(.orange)
      }
      Text(assist.enrollmentNote).font(.caption).foregroundStyle(.secondary)
      if assist.enrollingActive || !assist.enrollmentMessage.isEmpty {
        ProgressView(value: assist.enrollmentProgress)
        Text(assist.enrollmentMessage)
          .font(.caption)
          .foregroundStyle(assist.enrollmentMessage.contains("try again") || assist.enrollmentMessage.contains("didn't") ? .red : .secondary)
      }
      if !assist.enrollmentNote.hasPrefix("Voice enrolled") || assist.isRunning {
        Button(assist.enrollmentNote.hasPrefix("Voice enrolled") ? "Re-enroll my voice" : "Enroll my voice") {
          assist.enrollVoice()
        }
        .buttonStyle(.bordered)
        .disabled(assist.phase == .thinking || assist.phase == .speaking)
      }
      HStack {
        Button("Session history") { showAssistHistory = true }
        Button("Timing") { showAssistDebug = true }
      }
      .font(.footnote)
      .buttonStyle(.bordered)
      if assist.exchanges.isEmpty {
        Text("No questions yet.").font(.subheadline).foregroundStyle(.secondary)
      } else {
        ForEach(assist.exchanges) { item in
          VStack(alignment: .leading, spacing: 2) {
            Text(item.question).font(.subheadline)
            Text(item.answer).font(.subheadline.bold())
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onTapGesture(count: 2) { assist.repeatLast() }
        Button("Repeat last answer") { assist.repeatLast() }
          .buttonStyle(.bordered)
      }
    }
    .sheet(isPresented: $showAssistHistory) { AssistHistoryView().environmentObject(assist) }
    .sheet(isPresented: $showAssistDebug) { AssistDebugView().environmentObject(assist) }
    .sheet(isPresented: $assist.showConsent) {
      ConversationConsentView(
        onAgree: {
          if assistant.state.isRunning { assistant.stop() }
          assist.acceptConsentAndStart()
        },
        onNotNow: { assist.showConsent = false }
      )
    }
  }

  private func toggleAssist() {
    if assist.isRunning {
      assist.stop(reason: "you tapped Stop")
      return
    }
    if assistant.punchListActive { return }
    if !ConversationAssistSettings.load().consentAccepted {
      assist.showConsent = true
      return
    }
    if assistant.state.isRunning { assistant.stop() }
    assist.start()
  }

  private var assistColor: Color {
    switch assist.phase {
    case .off: return .gray
    case .listening: return .green
    case .paused: return .orange
    case .thinking: return .blue
    case .speaking: return .purple
    case .failed: return .red
    }
  }

  private var assistantHelp: String {
    let phrase = AppSettings.load().wakePhrase
    let require = AppSettings.load().requireWakePhrase
    if assistant.punchListActive {
      if require {
        return "Say “\(phrase)”, then the controller, station and the problem. Say “\(phrase), site …” to name the property, “undo” to drop the last item, or “\(phrase), done” to send the list to JB. You can also type a note."
      }
      return "Describe each problem. Say “site …”, “undo”, or “done” to send the list to JB. You can also type a note."
    }
    if require {
      return "Say “\(phrase)”, then your question. “Tell JB …” sends a message to JB. Or say “start punch list”."
    }
    return "Speak a question, or say “tell JB …” to send a message. Or say “start punch list”."
  }

  private var jbInboxCard: some View {
    card("JB inbox") {
      if assistant.jb.pendingCount > 0 {
        Text("Waiting for \(assistant.jb.pendingCount) reply\(assistant.jb.pendingCount == 1 ? "" : "s") from JB.")
          .font(.footnote).foregroundStyle(.secondary)
        ForEach(assistant.jb.pending.filter { !$0.isExpired }) { req in
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "hourglass").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
              Text(req.text).lineLimit(2)
              Text("Asked \(req.sentAt.formatted(date: .omitted, time: .shortened)) • still waiting")
                .font(.caption2).foregroundStyle(.secondary)
            }
          }
          .font(.footnote)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      if assistant.jb.inbox.isEmpty && assistant.jb.pendingCount == 0 {
        Text("Replies from JB will show up here.").font(.footnote).foregroundStyle(.secondary)
      }
      ForEach(assistant.jb.inbox.prefix(8)) { item in
        VStack(alignment: .leading, spacing: 2) {
          Text(item.text)
          Text(item.receivedAt.formatted(date: .omitted, time: .shortened))
            .font(.caption2).foregroundStyle(.secondary)
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  private func card<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title.uppercased()).font(.caption.bold()).foregroundStyle(.secondary)
      content()
    }
    .padding()
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
  }
}

/// Separate view so it re-renders on the listener's own @Published changes.
private struct LiveTranscriptView: View {
  @ObservedObject var listener: WakeWordListener
  var body: some View {
    if !listener.liveTranscript.isEmpty {
      Text("“\(listener.liveTranscript)”").font(.footnote).foregroundStyle(.secondary)
    }
  }
}

private struct AssistHistoryView: View {
  @EnvironmentObject var assist: ConversationAssistCoordinator
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Group {
        if assist.history.isEmpty {
          Text("No saved questions yet. Answers stay here after you stop listening. Audio is never stored.")
            .font(.footnote).foregroundStyle(.secondary).padding()
        } else {
          List(assist.history) { item in
            VStack(alignment: .leading, spacing: 4) {
              Text(item.question)
              Text(item.answer).bold()
              Text(item.at.formatted(date: .omitted, time: .shortened))
                .font(.caption2).foregroundStyle(.secondary)
            }
          }
        }
      }
      .navigationTitle("Session history")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
        ToolbarItem(placement: .primaryAction) {
          Button("Clear all", role: .destructive) { assist.clearHistory() }
            .disabled(assist.history.isEmpty)
        }
      }
    }
  }
}

private struct AssistDebugView: View {
  @EnvironmentObject var assist: ConversationAssistCoordinator
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        if assist.timings.isEmpty {
          Text("No timed answers yet.").foregroundStyle(.secondary)
        }
        ForEach(assist.timings) { item in
          VStack(alignment: .leading, spacing: 4) {
            Text(item.question).lineLimit(2)
            Text("\(item.path)  detect \(item.detectMs) ms · answer \(item.answerMs) ms · speak \(item.speakMs) ms")
              .font(.caption.monospacedDigit())
          }
        }
        Section("Audio") {
          if assist.audioLog.isEmpty {
            Text("No audio log yet.").foregroundStyle(.secondary)
          }
          ForEach(Array(assist.audioLog.enumerated()), id: \.offset) { _, line in
            Text(line).font(.caption2)
          }
        }
      }
      .navigationTitle("Timing")
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
  }
}

private struct ConversationConsentView: View {
  var onAgree: () -> Void
  var onNotNow: () -> Void

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Text(ConversationAssistNotice.body)
            .font(.body)
          Button(action: onAgree) {
            Text("I understand — people with me know")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent)
          Button("Not now", role: .cancel, action: onNotNow)
            .frame(maxWidth: .infinity)
        }
        .padding()
      }
      .navigationTitle(ConversationAssistNotice.title)
      .navigationBarTitleDisplayMode(.inline)
    }
  }
}

private struct PunchSiteField: View {
  var onSet: (String) -> Void
  @State private var site = ""
  var body: some View {
    HStack {
      TextField("Site / property", text: $site)
        .textFieldStyle(.roundedBorder)
      Button("Set site") { onSet(site); site = "" }
        .disabled(site.trimmingCharacters(in: .whitespaces).isEmpty)
    }
  }
}
