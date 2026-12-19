import AssistantCore
import SwiftUI

/// What the assistant knows, by layers: what it always has in mind, its topics with their facts, and the archive it searches when needed.
struct MemoryView: View {
    private let mind = Mind.shared
    private let store = MemoryStore()
    @State private var notes: [MemoryNote] = []
    @State private var topics: [KnowledgeStore.Topic] = []
    @State private var places: [String: KnowledgeStore.Placement] = [:]
    @State private var archived = 0
    @State private var query = ""
    @State private var hits: [KnowledgeStore.Hit] = []
    @State private var newNote = ""
    @State private var opened: Set<String> = []
    @State private var learning = false
    @State private var learned: String?

    private var core: [MemoryNote] { notes.filter { places[$0.id]?.core == true && places[$0.id]?.replaced != true } }
    private func inside(_ topic: String) -> [MemoryNote] { notes.filter { places[$0.id]?.topic == topic && places[$0.id]?.replaced != true } }
    private var loose: [MemoryNote] { notes.filter { places[$0.id]?.topic == nil && places[$0.id]?.core != true && places[$0.id]?.replaced != true } }
    private var old: [MemoryNote] { notes.filter { places[$0.id]?.replaced == true } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeader(title: "Memory", subtitle: "What I know about you. It stays on this Mac, and you can change any of it.")
                if query.isEmpty { layers } else { results }
            }
            .frame(maxWidth: 760).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Search everything I know")
        .navigationTitle("Memory")
        .onChange(of: query) { hits = query.isEmpty ? [] : mind.knowledge?.recall(query, limit: 20) ?? [] }
        .task { while !Task.isCancelled { reload(); try? await Task.sleep(nanoseconds: 3_000_000_000) } }
    }

    @ViewBuilder private var layers: some View {
        HStack {
            TextField("Add something to remember…", text: $newNote).textFieldStyle(.roundedBorder).onSubmit(add)
            Button("Add", action: add).disabled(newNote.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        HStack(spacing: 10) {
            Text("\(notes.count - old.count) facts in \(topics.count) topics, and \(archived) conversations and materials I can search").font(.callout).foregroundStyle(.secondary)
            Spacer()
            if let learned { Text(learned).font(.caption).foregroundStyle(.secondary) }
            Button { learnNow() } label: { if learning { ProgressView().controlSize(.small) } else { Text("Learn from Conversations") } }
                .disabled(learning).help("Read what you wrote since last time and note what will still matter. It also happens by itself when nothing else is going on.")
        }
        if notes.isEmpty && topics.isEmpty {
            ContentUnavailableView("Nothing yet", systemImage: "brain", description: Text("Tell me about your preferences, people and projects and I’ll remember them."))
                .frame(maxWidth: .infinity).padding(.top, 20)
        }
        if !core.isEmpty { section(String(localized: "Always in mind"), core) }
        if !topics.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Topics").font(.headline)
                VStack(spacing: 0) {
                    ForEach(topics) { topic in
                        DisclosureGroup(isExpanded: Binding(get: { opened.contains(topic.id) }, set: { if $0 { opened.insert(topic.id) } else { opened.remove(topic.id) } })) {
                            VStack(spacing: 0) { ForEach(inside(topic.id)) { row($0) } }.padding(.top, 4)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack { Text(topic.name).font(.body.weight(.medium)); Text("\(topic.notes)").font(.caption).foregroundStyle(.tertiary) }
                                if !topic.summary.isEmpty { Text(topic.summary).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                            }
                        }
                        .padding(.vertical, 10).padding(.horizontal, 14)
                        if topic.id != topics.last?.id { Divider().padding(.leading, 14) }
                    }
                }
                .surface(padding: 0)
            }
        }
        if !loose.isEmpty { section(topics.isEmpty && core.isEmpty ? String(localized: "Facts") : String(localized: "Not sorted yet"), loose) }
        if !old.isEmpty { section(String(localized: "Replaced by something newer"), old) }
    }

    @ViewBuilder private var results: some View {
        if hits.isEmpty { ContentUnavailableView.search(text: query).frame(maxWidth: .infinity).padding(.top, 30) }
        else {
            VStack(spacing: 0) {
                ForEach(hits, id: \.ref) { hit in
                    Button { open(hit) } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: symbol(hit)).foregroundStyle(.tint).frame(width: 20).padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                if !hit.ref.hasPrefix("note:") { Text(hit.title).font(.body.weight(.medium)).lineLimit(1) }
                                Text(hit.excerpt).font(.callout).foregroundStyle(hit.ref.hasPrefix("note:") ? .primary : .secondary).lineLimit(3).multilineTextAlignment(.leading)
                                if let date = hit.date { Text(date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.tertiary) }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 10).padding(.horizontal, 14).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if hit.ref != hits.last?.ref { Divider().padding(.leading, 46) }
                }
            }
            .surface(padding: 0)
        }
    }

    private func symbol(_ hit: KnowledgeStore.Hit) -> String {
        ["topic": "square.stack", "note": "brain", "chat": "bubble.left.and.text.bubble.right", "transcript": "waveform", "material": "doc.richtext"][hit.ref.split(separator: ":").first.map(String.init) ?? ""] ?? "doc"
    }

    private func open(_ hit: KnowledgeStore.Hit) {
        let parts = hit.ref.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "chat": if let id = UUID(uuidString: parts[1]) { AppModel.openConversation(id) }
        case "transcript": if let id = UUID(uuidString: parts[1]) { AppModel.show(.job(id)) }
        case "material": AppModel.show(.material(parts[1]))
        case "topic": query = ""; opened.insert(parts[1])
        default: if let topic = places[parts[1]]?.topic { query = ""; opened.insert(topic) }
        }
    }

    private func section(_ title: String, _ items: [MemoryNote]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(spacing: 0) {
                ForEach(items) { note in
                    row(note).padding(.horizontal, 14)
                    if note.id != items.last?.id { Divider().padding(.leading, 14) }
                }
            }
            .surface(padding: 0)
        }
    }

    private func row(_ note: MemoryNote) -> some View {
        let place = places[note.id]
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(note.text).textSelection(.enabled).strikethrough(place?.replaced == true, color: .secondary).foregroundStyle(place?.replaced == true ? .secondary : .primary)
                HStack(spacing: 6) {
                    Text(note.created.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.tertiary)
                    if note.origin == "learned" { Text("learned from a conversation").font(.caption).foregroundStyle(.tertiary) }
                    ForEach(note.tags, id: \.self) { Text($0).font(.caption2).padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
                }
            }
            Spacer()
            if place?.replaced != true {
                Button { try? mind.knowledge?.place(note: note.id, topic: place?.topic, core: !(place?.core ?? false)); reload() } label: { Image(systemName: place?.core == true ? "pin.fill" : "pin") }
                    .buttonStyle(.borderless).foregroundStyle(place?.core == true ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .help(place?.core == true ? String(localized: "Always in mind. Click to keep it only in its topic.") : String(localized: "Keep this always in mind"))
                    .accessibilityLabel(place?.core == true ? String(localized: "Always in mind") : String(localized: "Keep this always in mind"))
            }
            Button { _ = try? store.forget(id: note.id); reload() } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Forget this").accessibilityLabel("Forget this")
        }
        .padding(.vertical, 9)
    }

    private func reload() {
        notes = store.all().sorted { $0.created > $1.created }
        topics = mind.knowledge?.topics() ?? []
        places = mind.knowledge?.placements() ?? [:]
        archived = mind.knowledge?.counts().sources ?? 0
    }

    private func learnNow() {
        learning = true
        Task {
            let count = await mind.learnNow()
            learned = count == 0 ? String(localized: "Nothing new") : String(localized: "Learned \(count)")
            learning = false
            reload()
        }
    }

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
    @AppStorage(DefaultsKey.agentMode) private var mode = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "Routines", subtitle: mode == ApprovalMode.unsupervised.rawValue ? "Things I do on my own. In Unsupervised mode I do everything they need, without asking." : "Things I do on my own. While you’re away I can read and notify, nothing more.")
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
    @State private var today = 0.0
    @State private var month = 0.0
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
                if month > 0 {
                    HStack(spacing: 8) {
                        Pill(title: String(localized: "Today: \(today.formatted(.currency(code: "USD")))"), symbol: "dollarsign.circle")
                        Pill(title: String(localized: "Last 30 days: \(month.formatted(.currency(code: "USD")))"), symbol: "calendar")
                    }
                }
                catchUp
                if events.isEmpty {
                    ContentUnavailableView(String(localized: "Nothing yet"), systemImage: "list.bullet.rectangle", description: Text("Actions, approvals and blocked attempts show up here."))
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
        .task { while !Task.isCancelled { refresh(); try? await Task.sleep(nanoseconds: 3_000_000_000) } }
    }

    private func refresh() {
        events = AppModel.activity.recent(limit: 300)
        today = AppModel.usage.day().spend
        month = AppModel.usage.spend(days: 30)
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
                    if event.source == "routine" { Pill(title: String(localized: "Routine"), symbol: "clock") .scaleEffect(0.85, anchor: .leading) }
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
        let fallback = String(localized: "\(recent.count) things in the last day.") + (blocked > 0 ? " " + String(localized: "\(blocked) blocked.") : "")
        summary = await Notifier.narrator().catchUp(events: lines, fallback: fallback)
    }
}
