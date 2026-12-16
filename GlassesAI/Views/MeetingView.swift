import SwiftUI
import UniformTypeIdentifiers

struct MeetingView: View {
  @EnvironmentObject var meeting: MeetingCoordinator
  @State private var title = ""
  @State private var query = ""
  @State private var paste = ""
  @State private var showImport = false
  @State private var showFile = false

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text(meeting.engine.session?.isOpen == true ? meeting.listeningTitle : meeting.deviceBadge)
            .font(.headline)
          Text(meeting.statusLabel).font(.footnote).foregroundStyle(.secondary)
          if meeting.engine.session?.isOpen == true, !meeting.capturePaused {
            LevelMeterBar(level: meeting.inputLevel)
          }
          if meeting.noAudioWarning {
            Text("No audio from \(meeting.deviceBadge).")
              .font(.caption).foregroundStyle(.orange)
            Button("Use iPhone microphone") { meeting.usePhoneMicrophone() }
          }
          if let banner = meeting.routeBanner {
            Text(banner).font(.caption).foregroundStyle(.orange)
          }
          TextField("Meeting title", text: $title)
          if meeting.engine.session?.isOpen == true {
            Button("End meeting", role: .destructive) { meeting.end() }
            Picker("Source", selection: sourceBinding) {
              Text("In person").tag(MeetingSource.inPerson)
              Text("Zoom").tag(MeetingSource.zoom)
              Text("Phone mic").tag(MeetingSource.phoneMic)
            }
            Button("Bookmark last line") { meeting.toggleBookmarkLast() }
            Button("Import Zoom transcript") { showImport = true }
          } else {
            Button("Start meeting") { meeting.start(title: title) }
              .buttonStyle(.borderedProminent)
          }
        }
        if let session = meeting.engine.session {
          Section("Live transcript") {
            ForEach(session.segments) { segment in
              if let note = segment.switchNote {
                Text(note).font(.caption.bold()).foregroundStyle(.orange)
              }
              Text(segment.capturePaused ? "\(segment.source.label) (paused capture) — \(segment.deviceLabel)" : segment.deviceLabel)
                .font(.caption).foregroundStyle(.secondary)
              ForEach(segment.lines) { line in
                Text("\(line.speaker): \(line.text)")
                  .fontWeight(session.bookmarks.contains(line.id) ? .bold : .regular)
              }
            }
            if !meeting.liveLine.isEmpty {
              Text(meeting.liveLine).foregroundStyle(.secondary)
            }
          }
          if !session.summary.isEmpty || !session.actionItems.isEmpty || !session.decisions.isEmpty {
            Section("Notes") {
              if !session.summary.isEmpty { Text(session.summary) }
              ForEach(session.actionItems.filter { !$0.isEmpty && $0 != "-" }, id: \.self) { Text("• \($0)") }
              ForEach(session.decisions.filter { !$0.isEmpty && $0 != "-" }, id: \.self) { Text("Decision: \($0)") }
              Button("Share markdown") { meeting.exportCurrent() }
            }
          }
        }
        Section("Past meetings") {
          TextField("Search", text: $query)
          ForEach(MeetingSearch.filter(meeting.past, query: query)) { item in
            VStack(alignment: .leading, spacing: 4) {
              Text(item.title).bold()
              Text(item.summary).font(.caption).lineLimit(2)
              Text(item.transcriptText(limit: 180)).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
            }
          }
        }
        Section {
          Text(ZoomCloudTranscript.status).font(.caption).foregroundStyle(.secondary)
          Text("While Zoom is the active audio app, capture pauses. When the call ends, this same meeting continues from the glasses, AirPods, or whichever microphone is connected. You can paste a Zoom .vtt or .txt to fill the gap.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Meeting")
      .sheet(isPresented: $showImport) { importSheet }
      .fileImporter(isPresented: $showFile, allowedContentTypes: [.plainText, .text, .data]) { result in
        if case .success(let url) = result, url.startAccessingSecurityScopedResource() {
          defer { url.stopAccessingSecurityScopedResource() }
          if let text = try? String(contentsOf: url, encoding: .utf8) { meeting.importTranscript(text) }
        }
      }
      .sheet(isPresented: Binding(get: { meeting.shareURL != nil }, set: { if !$0 { meeting.shareURL = nil } })) {
        if let url = meeting.shareURL { ActivityShareView(items: [url]) }
      }
      .alert("This meeting has been quiet", isPresented: $meeting.showIdlePrompt) {
        Button("Keep going") { meeting.keepGoing() }
        Button("End meeting", role: .destructive) { meeting.confirmIdleEnd() }
      } message: {
        Text("No speech for the idle time in Settings. End it, or keep the same meeting open.")
      }
    }
  }

  private struct LevelMeterBar: View {
  var level: Double
  var body: some View {
    GeometryReader { geo in
      ZStack(alignment: .leading) {
        Capsule().fill(Color.secondary.opacity(0.25))
        Capsule().fill(Color.green)
          .frame(width: max(4, geo.size.width * CGFloat(min(1, max(0, level)))))
      }
    }
    .frame(height: 8)
    .accessibilityLabel("Microphone level")
  }
}

private var sourceBinding: Binding<MeetingSource> {
    Binding(
      get: { meeting.engine.session?.segments.last?.source ?? .inPerson },
      set: { meeting.pick(source: $0) }
    )
  }

  private var importSheet: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: 12) {
        Text("Paste a Zoom transcript (.vtt or .txt). Timed lines are placed in the Zoom portion of this meeting.")
          .font(.footnote)
        TextEditor(text: $paste).border(.quaternary)
        Button("Merge into this meeting") {
          meeting.importTranscript(paste)
          paste = ""
          showImport = false
        }
        .buttonStyle(.borderedProminent)
        .disabled(paste.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Button("Choose a file") { showFile = true }
      }
      .padding()
      .navigationTitle("Import Zoom")
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { showImport = false } } }
    }
  }
}
