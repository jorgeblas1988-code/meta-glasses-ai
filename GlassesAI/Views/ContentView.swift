import MWDATCore
import SwiftUI

struct ContentView: View {
  @EnvironmentObject var glasses: GlassesManager
  @EnvironmentObject var assistant: AssistantCoordinator
  @AppStorage(Keys.provider) private var providerRaw = Defaults.provider
  @State private var showSettings = false
  @State private var showPunchLists = false
  @State private var typedQuestion = ""
  @State private var typedPunch = ""
  @AppStorage(Keys.alwaysListening) private var alwaysListening = Defaults.alwaysListening

  private var provider: AIProvider { AIProvider(rawValue: providerRaw) ?? .xai }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          jarvisCard
          providerCard
          glassesCard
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
      .sheet(isPresented: $showSettings) { SettingsView().environmentObject(assistant) }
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

  /// Prominent Always-Listening toggle + Push-to-Talk button for Jarvis.
  private var jarvisCard: some View {
    card("Jarvis") {
      Toggle(isOn: Binding(
        get: { alwaysListening && assistant.state.isRunning || (alwaysListening && assistant.pushToTalkActive) },
        set: { on in
          alwaysListening = on
          assistant.setAlwaysListening(on)
        }
      )) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Always-Listening").font(.headline)
          Text("Wake word “Hey Jarvis” all the time. Turn off while listening to music on AirPods so they stay in high-quality playback.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      Button {
        assistant.startPushToTalk()
      } label: {
        Label(assistant.pushToTalkActive ? "Listening… ask Jarvis" : "Talk to Jarvis", systemImage: "mic.fill")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .tint(.indigo)
      .controlSize(.large)
      .disabled(assistant.pushToTalkActive || assistant.punchListActive)
      Text("Push-to-Talk captures one question without the wake phrase. Also available from the Action Button, Shortcuts, and Siri as “Talk to Jarvis”.")
        .font(.footnote).foregroundStyle(.secondary)
      if !assistant.audioSourceLabel.isEmpty {
        Text("Last mic: \(assistant.audioSourceLabel)").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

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
