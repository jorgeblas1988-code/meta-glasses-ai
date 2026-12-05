import SwiftUI

/// Guided “say the wake phrase 3–5 times” sheet used from Settings.
struct WakeTrainingView: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject var assistant: AssistantCoordinator

  let phrase: String
  let requireOnDevice: Bool
  let allowPhoneFallback: Bool
  var onSaved: ([String]) -> Void

  @StateObject private var trainer: WakePhraseTrainer
  @State private var autoAdvance: Task<Void, Never>?

  init(phrase: String, requireOnDevice: Bool, allowPhoneFallback: Bool, onSaved: @escaping ([String]) -> Void) {
    self.phrase = phrase
    self.requireOnDevice = requireOnDevice
    self.allowPhoneFallback = allowPhoneFallback
    self.onSaved = onSaved
    _trainer = StateObject(wrappedValue: WakePhraseTrainer(
      phrase: phrase,
      requireOnDevice: requireOnDevice,
      allowPhoneFallback: allowPhoneFallback
    ))
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(trainer.prompt)
            .font(.body)
          if !trainer.routeSummary.isEmpty {
            Text(trainer.routeSummary)
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          if !trainer.liveTranscript.isEmpty, trainer.phase == .listening {
            Text("Hearing: “\(trainer.liveTranscript)”")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } header: {
          Text("Say “\(phrase)”")
        } footer: {
          Text("Use the same microphone you’ll wake with (the glasses, if they’re connected). Apple often writes the name differently — those spellings become aliases for this phrase.")
        }

        if !trainer.takes.isEmpty {
          Section("Heard") {
            ForEach(Array(trainer.takes.enumerated()), id: \.offset) { i, name in
              Text("\(i + 1). \(name)")
            }
            Text("Will save: \(trainer.distinctNames.joined(separator: ", "))")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }

        Section {
          switch trainer.phase {
          case .idle, .ready, .needMore, .heard, .failed:
            Button(trainer.takes.isEmpty ? "Start" : "Say it again") {
              Task { await trainer.startAttempt() }
            }
            .disabled(phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          case .listening:
            Text("Listening…")
              .foregroundStyle(.secondary)
          case .finished:
            Text("That’s enough takes.")
              .foregroundStyle(.secondary)
          }

          if trainer.canFinish {
            Button("Save learned names") { saveAndClose() }
          }
        }

        if case .failed(let message) = trainer.phase {
          Section {
            Text(message)
              .foregroundStyle(.red)
              .font(.footnote)
          }
        }
      }
      .navigationTitle("Train wake phrase")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { close(saved: false) }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { saveAndClose() }
            .disabled(!trainer.canFinish)
        }
      }
      .onAppear {
        assistant.pauseForWakeTraining()
        trainer.prepare()
      }
      .onDisappear {
        autoAdvance?.cancel()
        trainer.cancel()
        assistant.resumeAfterWakeTraining()
      }
      .onChange(of: trainer.phase) { _, phase in
        autoAdvance?.cancel()
        if case .heard = phase, trainer.takes.count < trainer.minTakes, trainer.canAddMore {
          autoAdvance = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            await trainer.startAttempt()
          }
        }
      }
    }
  }

  private func saveAndClose() {
    guard trainer.canFinish else { return }
    trainer.finish()
    onSaved(trainer.distinctNames)
    close(saved: true)
  }

  private func close(saved: Bool) {
    _ = saved
    autoAdvance?.cancel()
    trainer.cancel()
    dismiss()
  }
}
