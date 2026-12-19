import AssistantCore
import SwiftUI

/// Past conversations: find one, read it, carry on from where it stopped.
struct HistoryView: View {
    @Environment(AgentSession.self) private var agent
    @Environment(Navigation.self) private var navigation
    @State private var query = ""
    @State private var items: [ConversationSummary] = []
    @State private var confirmingDelete = false

    private var store: HistoryStore? { AppModel.history.store }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "History", subtitle: "Our past conversations. They stay on this Mac, and you can pick any of them up again.")
                if items.isEmpty {
                    ContentUnavailableView(query.isEmpty ? String(localized: "Nothing yet") : String(localized: "No matches"), systemImage: "clock.arrow.circlepath",
                                           description: Text(query.isEmpty ? String(localized: "Conversations show up here once you ask me something.") : String(localized: "Try another word.")))
                        .frame(maxWidth: .infinity).padding(.top, 30)
                } else {
                    VStack(spacing: 0) {
                        ForEach(items) { item in
                            row(item)
                            if item.id != items.last?.id { Divider().padding(.leading, 14) }
                        }
                    }
                    .surface(padding: 0)
                    if agent.isBusy { Text("I’m working in the current conversation. You can open another one when I finish.").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .frame(maxWidth: 760).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Search conversations")
        .navigationTitle("History")
        .toolbar {
            Button { confirmingDelete = true } label: { Label("Delete All", systemImage: "trash") }
                .help("Delete every saved conversation").disabled(items.isEmpty)
        }
        .confirmationDialog("Delete every saved conversation?", isPresented: $confirmingDelete) {
            Button("Delete All", role: .destructive) { Log.attempt(.history, "Delete the history") { try store?.deleteAllConversations() }; reload() }
        } message: { Text("This cannot be undone.") }
        .task(id: query) {
            try? await Task.sleep(nanoseconds: 150_000_000)
            while !Task.isCancelled { reload(); try? await Task.sleep(nanoseconds: 3_000_000_000) }
        }
    }

    private func row(_ item: ConversationSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button { AppModel.openConversation(item.id) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).lineLimit(1)
                    if !item.excerpt.isEmpty { Text(item.excerpt).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
                    HStack(spacing: 6) {
                        Text(item.updated.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.tertiary)
                        if item.kind == .routine { Text("Routine").font(.caption2).padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
                        if item.kind == .task { Text("Task").font(.caption2).padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
                        if item.id == agent.conversationID { Text("Open now").font(.caption2).padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(agent.isBusy && item.id != agent.conversationID)
            Button { Log.attempt(.history, "Delete a conversation") { try store?.deleteConversation(item.id) }; reload() } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Delete").accessibilityLabel("Delete")
        }
        .padding(.vertical, 10).padding(.horizontal, 14)
    }

    private func reload() { items = store?.conversations(matching: query) ?? [] }
}
