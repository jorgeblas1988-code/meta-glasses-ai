import AVFoundation
import PhotosUI
import SwiftUI
import UIKit

/// Settings > JB link: import from QR or paste, show only masked secrets, test the webhook.
struct JBLinkSettingsView: View {
  @Binding var showScanner: Bool
  @Binding var pendingQRCode: String?
  @Binding var scannerError: String?

  @AppStorage(Keys.sendNonTrivialToJB) private var sendNonTrivialToJB = Defaults.sendNonTrivialToJB
  @AppStorage(Keys.routeWorkToJB) private var routeWorkToJB = Defaults.routeWorkToJB
  @State private var config = JBLinkStore.load()
  @State private var paste = ""
  @State private var secretDraft = ""
  @State private var message: String?
  @State private var testing = false
  @State private var showPaste = false
  @State private var repoDraft = ""
  @State private var photoItem: PhotosPickerItem?

  var body: some View {
    Section("JB link") {
      Text("Sends “tell JB” requests and finished punch lists to your inbox. Everything below is stored in the Keychain, never in the app bundle. The routine webhook secret isn't in the QR — paste it here from the Grok Bot routine panel.")
        .font(.footnote).foregroundStyle(.secondary)

      statusLine(config.webhookStatus, ready: config.webhookReady)
      statusLine(config.githubStatus, ready: config.githubReady)

      if !config.webhookURL.isEmpty || !config.githubToken.isEmpty || !config.webhookSecret.isEmpty {
        labeled("Webhook", config.maskedURL())
        labeled("Secret", config.maskedSecret())
        labeled("GitHub token", config.maskedToken())
        labeled("Repo", config.resolvedRepo)
      } else {
        Text("Not configured yet.").font(.footnote).foregroundStyle(.secondary)
      }

      VStack(alignment: .leading, spacing: 8) {
        SecureField("Webhook secret", text: $secretDraft)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
          .textContentType(.password)
        HStack {
          Button("Paste") { pasteSecretFromClipboard() }
          Button("Save secret") { saveSecret() }
            .disabled(secretDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .buttonStyle(.bordered)
      }

      HStack {
        Button("Import from QR") { Task { await requestCameraThenScan() } }
        PhotosPicker(selection: $photoItem, matching: .images) {
          Text("Import from Photos")
        }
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

      Toggle("Send work questions to JB", isOn: $routeWorkToJB)
      Text("When this is on (the default), questions about your own work — schedule, email and messages, properties and sites, controllers, stations, meters, water use, work orders, punch lists, Nissho, reminders — go to JB automatically, and the assistant says “Asking JB” right away. General knowledge, what the glasses see, and quick chat stay with Grok. “Tell JB / Ask JB / Pregúntale a JB” always goes to JB; “Ask Grok …” always stays with Grok. JB's reply plays a short tone and is read aloud when it arrives.")
        .font(.footnote).foregroundStyle(.secondary)

      Toggle("Send non-trivial requests to JB", isOn: $sendNonTrivialToJB)
      Text("When this is on, longer or action-y questions (“email…”, “remind…”) are sent to JB. Quick questions like “what am I looking at?” still go to the selected AI. “Hey JB, tell JB …” always goes to JB.")
        .font(.footnote).foregroundStyle(.secondary)

      Button(testing ? "Testing…" : "Test JB link") { test() }
        .disabled(testing || !config.webhookReady)
        .buttonStyle(.borderedProminent)
      if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
      if config.webhookReady || config.githubReady || !config.webhookSecret.isEmpty {
        Button("Remove JB link", role: .destructive) { clear() }
      }
    }
    .onAppear {
      config = JBLinkStore.load()
      repoDraft = config.resolvedRepo
    }
    .onChange(of: pendingQRCode) { _, code in
      guard let code, !code.isEmpty else { return }
      pendingQRCode = nil
      importJSON(code)
    }
    .onChange(of: scannerError) { _, err in
      guard let err, !err.isEmpty else { return }
      scannerError = nil
      message = err
    }
    .onChange(of: photoItem) { _, item in
      guard let item else { return }
      Task { await importFromPhoto(item) }
    }
  }

  private func statusLine(_ text: String, ready: Bool) -> some View {
    Label(text, systemImage: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
      .foregroundStyle(ready ? .green : .orange)
      .font(.subheadline.weight(.semibold))
  }

  private func labeled(_ title: String, _ value: String) -> some View {
    LabeledContent(title) { Text(value.isEmpty ? "—" : value).foregroundStyle(.secondary) }
  }

  private func requestCameraThenScan() async {
    let status = AVCaptureDevice.authorizationStatus(for: .video)
    let granted: Bool
    switch status {
    case .authorized:
      granted = true
    case .notDetermined:
      granted = await AVCaptureDevice.requestAccess(for: .video)
    default:
      granted = false
    }
    if granted {
      showScanner = true
    } else {
      message = "Camera access is off. Enable it in iOS Settings > Glasses AI, or use Import from Photos to scan a screenshot of the QR."
    }
  }

  private func importFromPhoto(_ item: PhotosPickerItem) async {
    await MainActor.run { photoItem = nil }
    do {
      guard let data = try await item.loadTransferable(type: Data.self),
            let image = UIImage(data: data) else {
        await MainActor.run { message = "Couldn't read that photo." }
        return
      }
      guard let code = QRCodeImageDetector.string(in: image) else {
        await MainActor.run { message = "No QR code was found in that photo. Try a clearer screenshot." }
        return
      }
      await MainActor.run { importJSON(code) }
    } catch {
      await MainActor.run { message = "Couldn't read that photo." }
    }
  }

  private func pasteSecretFromClipboard() {
    let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if text.isEmpty {
      message = "The clipboard is empty."
      return
    }
    secretDraft = text
    message = "Secret pasted. Tap Save secret to store it in the Keychain."
  }

  private func saveSecret() {
    let secret = secretDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !secret.isEmpty else { return }
    do {
      try JBLinkStore.saveSecret(secret)
      secretDraft = ""
      config = JBLinkStore.load()
      message = "Secret saved. \(config.webhookStatus). \(config.githubStatus)."
    } catch { message = error.localizedDescription }
  }

  private func importJSON(_ raw: String) {
    do {
      let payload = try JBLinkStore.importJSON(raw)
      config = payload
      repoDraft = payload.resolvedRepo
      paste = ""
      showPaste = false
      message = "Imported. \(payload.webhookStatus). \(payload.githubStatus)."
    } catch {
      message = error.localizedDescription
    }
  }

  private func saveRepo() {
    let next = JBLinkPayload(
      webhookURL: JBLinkStore.load().webhookURL,
      webhookSecret: JBLinkStore.load().webhookSecret,
      githubToken: JBLinkStore.load().githubToken,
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
    repoDraft = config.resolvedRepo
    secretDraft = ""
    message = "JB link removed from the Keychain."
  }
}
