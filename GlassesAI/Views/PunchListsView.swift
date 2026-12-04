import SwiftUI

struct PunchListsView: View {
  @EnvironmentObject var assistant: AssistantCoordinator
  @Environment(\.dismiss) private var dismiss
  @State private var shareURL: URL?

  var body: some View {
    NavigationStack {
      List {
        if assistant.lists.isEmpty {
          Text("No punch lists yet. Start one from the main screen, or say “start punch list”.")
            .foregroundStyle(.secondary)
        }
        ForEach(assistant.lists) { list in
          Section {
            ForEach(list.items) { item in
              VStack(alignment: .leading, spacing: 4) {
                Text("Item \(item.number). \(item.summary)").font(.subheadline.bold())
                if item.status == .pendingAI {
                  Text("Pending details\(item.aiError.map { " — \($0)" } ?? "")")
                    .font(.caption).foregroundStyle(.orange)
                }
                Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                  .font(.caption2).foregroundStyle(.secondary)
                if let name = item.photoFileNames.first,
                   let data = assistant.store.photoData(listID: list.id, fileName: name),
                   let img = UIImage(data: data) {
                  Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
              }
            }
            if list.items.isEmpty { Text("No items.").foregroundStyle(.secondary) }
          } header: {
            VStack(alignment: .leading, spacing: 2) {
              Text(list.title)
              Text(headerLine(list)).font(.caption).foregroundStyle(.secondary)
            }
          } footer: {
            HStack {
              Button("Export zip") { assistant.exportShare(list: list); shareURL = assistant.shareURL }
              if list.pendingCount > 0 {
                Button("Fill in \(list.pendingCount) pending") { assistant.retryPending(in: list.id) }
              }
              Spacer()
              if assistant.currentList?.id != list.id || !assistant.punchListActive {
                Button("Delete", role: .destructive) { assistant.deleteList(list.id) }
              }
            }.font(.footnote)
          }
        }
      }
      .navigationTitle("Punch lists")
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
      .onAppear { assistant.reloadLists() }
      .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
        if let shareURL { ActivityShareView(items: [shareURL]) }
      }
    }
  }

  private func headerLine(_ list: PunchList) -> String {
    let n = list.items.count
    var parts = [n == 1 ? "1 item" : "\(n) items"]
    if list.pendingCount > 0 { parts.append("\(list.pendingCount) pending") }
    if let c = list.currentController { parts.append("controller \(c)") }
    parts.append(list.startedAt.formatted(date: .abbreviated, time: .shortened))
    return parts.joined(separator: " · ")
  }
}
