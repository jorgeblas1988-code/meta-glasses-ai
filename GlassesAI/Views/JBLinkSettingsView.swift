import SwiftUI

/// Settings > JB link: import from QR or paste, show only masked secrets, test the webhook.
struct JBLinkSettingsView: View {
  @AppStorage(Keys.sendNonTrivialToJB) private var sendNonTrivialToJB = Defaults.sendNonTrivialToJB
  @State private var config = JBLinkStore.load()
  @State private var paste = ""
  @State private var message: String?
  @State private var showScanner = false
  @State private var testing = false
  @State private var showPaste = false
  @State private var repoDraft = ""

  var body: some View {
    Section("JB link") {
      Text("Sends “tell JB” requests and finished punch lists to your inbox. Everything below is stored in the Keychain, never in the app bundle.")
        .font(.footnote).foregroundStyle(.secondary)

      if config.webhookReady || config.githubReady {
        labeled("Webhook", config.maskedURL())
        labeled("Secret", config.maskedSecret())
        labeled("GitHub token", config.maskedToken())
        labeled("Repo", config.repo)
      } else {
        Text("Not configured yet.").font(.footnote).foregroundStyle(.secondary)
      }

      HStack {
        Button("Import from QR") { showScanner = true }
        Button("Paste JSON") { showPaste.toggle() }
      }
      .buttonStyle(.bordered)

      if showPaste {
        TextEditor(text: $paste).frame(minHeight: 80)
        Button("Import pasted JSON") { importJSON(paste) }
          .disabled(paste.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          .buttonStyle(.bordered)
      }

      HStack {
        TextField("Repo (owner/name)", text: $repoDraft)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
        Button("Save repo") { saveRepo() }
          .disabled(repoDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }

      Toggle("Send non-trivial requests to JB", isOn: $sendNonTrivialToJB)
      Text("When this is on, longer or action-y questions (“email…”, “remind…”) are sent to JB. Quick questions like “what am I looking at?” still go to the selected AI. “Hey JB, tell JB …” always goes to JB.")
        .font(.footnote).foregroundStyle(.secondary)

      Button(testing ? "Testing…" : "Test JB link") { test() }
        .disabled(testing || !config.webhookReady)
        .buttonStyle(.borderedProminent)
      if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
      if config.webhookReady || config.githubReady {
        Button("Remove JB link", role: .destructive) { clear() }
      }
    }
    .onAppear {
      config = JBLinkStore.load()
      repoDraft = config.repo
    }
    .sheet(isPresented: $showScanner) {
      NavigationStack {
        QRScannerView(
          onCode: { code in showScanner = false; importJSON(code) },
          onError: { err in message = err }
        )
        .ignoresSafeArea()
        .navigationTitle("Scan QR")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showScanner = false } } }
      }
    }
  }

  private func labeled(_ title: String, _ value: String) -> some View {
    LabeledContent(title) { Text(value.isEmpty ? "—" : value).foregroundStyle(.secondary) }
  }

  private func importJSON(_ raw: String) {
    do {
      let payload = try JBLinkStore.importJSON(raw)
      config = payload
      repoDraft = payload.repo
      paste = ""
      showPaste = false
      message = "Imported. Webhook \(payload.webhookReady ? "ready" : "missing"), GitHub \(payload.githubReady ? "ready" : "missing")."
    } catch {
      message = error.localizedDescription
    }
  }

  private func saveRepo() {
    var next = JBLinkStore.load()
    next = JBLinkPayload(
      webhookURL: next.webhookURL,
      webhookSecret: next.webhookSecret,
      githubToken: next.githubToken,
      repo: repoDraft
    )
    do {
      try JBLinkStore.save(next)
      config = next
      message = "Repo saved."
    } catch { message = error.localizedDescription }
  }

  private func test() {
    testing = true
    message = nil
    Task {
      let status = await JBClient.shared.testLink()
      message = "Test result: \(status)"
      testing = false
    }
  }

  private func clear() {
    JBLinkStore.clear()
    config = JBLinkStore.load()
    repoDraft = config.repo
    message = "JB link removed from the Keychain."
  }
}
