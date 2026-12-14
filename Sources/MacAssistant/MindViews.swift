import AssistantCore
import SwiftUI

/// What the assistant remembers about you. Yours to read, add to and delete.
struct MemoryView: View {
    private let store = MemoryStore()
    @State private var notes: [MemoryNote] = []
    @State private var query = ""
    @State private var newNote = ""

    private var shown: [MemoryNote] {
        query.isEmpty ? notes : notes.filter { $0.text.localizedCaseInsensitiveContains(query) || $0.tags.contains { $0.localizedCaseInsensitiveContains(query) } }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "Memory", subtitle: "What I know about you. It stays on this Mac, and you can change any of it.")
                HStack {
                    TextField("Add something to remember…", text: $newNote).textFieldStyle(.roundedBorder).onSubmit(add)
                    Button("Add", action: add).disabled(newNote.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if shown.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "Nothing yet" : "No matches", systemImage: "brain",
                                           description: Text(query.isEmpty ? "Tell me about your preferences, people and projects and I’ll remember them." : "Try another word."))
                        .frame(maxWidth: .infinity).padding(.top, 30)
                } else {
                    VStack(spacing: 0) {
                        ForEach(shown) { note in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(note.text).textSelection(.enabled)
                                    HStack(spacing: 6) {
                                        Text(note.created.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.tertiary)
                                        ForEach(note.tags, id: \.self) { Text($0).font(.caption2).padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
                                    }
                                }
                                Spacer()
                                Button { _ = try? store.forget(id: note.id); reload() } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("Forget this")
                            }
                            .padding(.vertical, 10).padding(.horizontal, 14)
                            if note.id != shown.last?.id { Divider().padding(.leading, 14) }
                        }
                    }
                    .surface(padding: 0)
                }
            }
            .frame(maxWidth: 760).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Search memory")
        .navigationTitle("Memory")
        .task { while !Task.isCancelled { reload(); try? await Task.sleep(nanoseconds: 3_000_000_000) } }
    }

    private func reload() { notes = store.all().sorted { $0.created > $1.created } }

    private func add() {
        let text = newNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        _ = try? store.remember(text)
        newNote = ""
        reload()
    }
}

/// Things the assistant does on its own, on a schedule.
struct RoutinesView: View {
    private let store = AppModel.companion.routines
    @State private var routines: [Routine] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "Routines", subtitle: "Things I do on my own. While you’re away I can read and notify, nothing more.")
                if routines.isEmpty {
                    ContentUnavailableView("No routines", systemImage: "clock", description: Text("Ask me for one, for example “every weekday at 8, brief me on my calendar”."))
                        .frame(maxWidth: .infinity).padding(.top, 30)
                } else {
                    VStack(spacing: 0) {
                        ForEach(routines) { routine in
                            HStack(spacing: 12) {
                                IconTile(symbol: "clock", size: 34, tint: routine.enabled ? .accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(routine.title).font(.body.weight(.medium))
                                    Text(routine.schedule.summary).font(.caption).foregroundStyle(.secondary)
                                    Text(routine.prompt).font(.caption).foregroundStyle(.tertiary).lineLimit(2)
                                    if let last = routine.lastRun { Text("Last ran \(last.formatted(.relative(presentation: .named)))").font(.caption2).foregroundStyle(.tertiary) }
                                }
                                Spacer()
                                Toggle("", isOn: Binding(get: { routine.enabled }, set: { try? store.setEnabled(id: routine.id, $0); reload() }))
                                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                                Button { _ = try? store.remove(id: routine.id); reload() } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("Delete")
                            }
                            .padding(.vertical, 10).padding(.horizontal, 14)
                            if routine.id != routines.last?.id { Divider().padding(.leading, 60) }
                        }
                    }
                    .surface(padding: 0)
                }
            }
            .frame(maxWidth: 760).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
        .navigationTitle("Routines")
        .task { while !Task.isCancelled { reload(); try? await Task.sleep(nanoseconds: 3_000_000_000) } }
    }

    private func reload() { routines = store.all() }
}

/// Everything the assistant did, newest first, with a model-written catch-up for when you have been away.
struct ActivityView: View {
    @State private var events: [ActivityEvent] = []
    @State private var summary: String?
    @State private var summarizing = false

    private var days: [(day: Date, events: [ActivityEvent])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: events) { calendar.startOfDay(for: $0.time) }
        return grouped.keys.sorted(by: >).map { ($0, grouped[$0]!) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "Activity", subtitle: "What I did, including while you were away.")
                catchUp
                if events.isEmpty {
                    ContentUnavailableView("Nothing yet", systemImage: "list.bullet.rectangle", description: Text("Actions, approvals and blocked attempts show up here."))
                        .frame(maxWidth: .infinity).padding(.top, 20)
                } else {
                    ForEach(days, id: \.day) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.day.formatted(date: .complete, time: .omitted)).font(.headline)
                            VStack(spacing: 0) {
                                ForEach(group.events) { event in
                                    row(event)
                                    if event.id != group.events.last?.id { Divider().padding(.leading, 44) }
                                }
                            }
                            .surface(padding: 0)
                        }
                    }
                }
            }
            .frame(maxWidth: 760).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
        .navigationTitle("Activity")
        .task { while !Task.isCancelled { events = AppModel.activity.recent(limit: 300); try? await Task.sleep(nanoseconds: 3_000_000_000) } }
    }

    private var catchUp: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { Task { await summarize() } } label: { Label("Catch me up", systemImage: "sparkles") }
                    .disabled(summarizing || events.isEmpty)
                if summarizing { ProgressView().controlSize(.small) }
            }
            if let summary { Text(summary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ event: ActivityEvent) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol(event)).foregroundStyle(color(event)).frame(width: 20).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(friendlyStep(event.text)).lineLimit(2).truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(event.time.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.tertiary)
                    if event.source == "routine" { Pill(title: "Routine", symbol: "clock") .scaleEffect(0.85, anchor: .leading) }
                    if let detail = event.detail, !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 9).padding(.horizontal, 14)
    }

    private func symbol(_ event: ActivityEvent) -> String {
        switch event.kind {
        case .action: event.ok ? "checkmark.circle" : "xmark.circle"
        case .approval: event.ok ? "hand.thumbsup" : "hand.thumbsdown"
        case .blocked: "hand.raised.slash"
        case .finished: "flag.checkered"
        }
    }

    private func color(_ event: ActivityEvent) -> Color {
        switch event.kind {
        case .blocked: .orange
        case .action, .approval: event.ok ? .secondary : .red
        case .finished: .accentColor
        }
    }

    private func summarize() async {
        summarizing = true
        defer { summarizing = false }
        let recent = AppModel.activity.recent(limit: 60, since: Date().addingTimeInterval(-86_400))
        let lines = recent.reversed().map { "\($0.time.formatted(date: .omitted, time: .shortened)) \($0.kind.rawValue): \(friendlyStep($0.text))\($0.ok ? "" : " (did not succeed)")" }
        let blocked = recent.filter { $0.kind == .blocked }.count
        let fallback = "\(recent.count) things in the last day" + (blocked > 0 ? ", \(blocked) blocked." : ".")
        summary = await Notifier.narrator().catchUp(events: lines, fallback: fallback)
    }
}
