import SwiftUI
import AssistantCore

struct MainWindow: View {
    @Environment(JobQueue.self) private var queue
    @Environment(ConversationLibrary.self) private var library
    @Environment(Navigation.self) private var navigation
    @Environment(AgentSession.self) private var agent
    @Environment(ExtensionHost.self) private var extensions
    @Environment(Composer.self) private var composer

    @State private var confirmingClear = false
    private let taskCenter = AppModel.companion.tasks

    private var pendingApprovals: Int { agent.entries.filter { $0.kind == .permission && $0.resolution == .pending }.count }

    /// A page inside a section keeps its section marked in the list.
    private var listed: Binding<SidebarItem?> {
        Binding(get: {
            switch navigation.selection {
            case .material: .materials
            case .installed: .apps
            default: navigation.selection
            }
        }, set: { navigation.selection = $0 })
    }

    var body: some View {
        NavigationSplitView {
            List(selection: listed) {
                Label("Assistant", systemImage: "sparkle")
                    .badge(pendingApprovals)
                    .tag(SidebarItem.assistant)
                    .padding(.vertical, 2)
                Label("Materials", systemImage: "square.stack.3d.up").tag(SidebarItem.materials).padding(.vertical, 2)
                Label("Apps", systemImage: "square.grid.2x2").tag(SidebarItem.apps).padding(.vertical, 2)

                if !taskCenter.tasks.isEmpty {
                    Section {
                        if !taskCenter.conductor.entries.isEmpty { Label("Voice", systemImage: "waveform").tag(SidebarItem.task(0)).padding(.vertical, 2) }
                        ForEach(taskCenter.tasks.reversed()) { task in
                            TaskRow(task: task)
                                .tag(SidebarItem.task(task.number))
                                .contextMenu {
                                    if task.isActive { Button("Stop") { task.stop() } }
                                    else {
                                        if task.canContinue { Button("Continue") { taskCenter.resume(task) } }
                                        Button("Remove from List") { leave(task); taskCenter.remove(task) }
                                    }
                                }
                        }
                    } header: {
                        HStack {
                            Text("Tasks")
                            Spacer()
                            if taskCenter.tasks.contains(where: { !$0.isActive && !$0.canContinue }) {
                                Button("Clear") { taskCenter.tasks.filter { !$0.isActive && !$0.canContinue }.forEach(leave); taskCenter.removeFinished() }
                                    .buttonStyle(.borderless).font(.caption).help("Take finished tasks off the list. Their conversations stay in the history.")
                                    .padding(.trailing, 8)
                            }
                        }
                    }
                }

                Section("Mind") {
                    Label("History", systemImage: "clock.arrow.circlepath").tag(SidebarItem.history).padding(.vertical, 2)
                    Label("Memory", systemImage: "brain").tag(SidebarItem.memory).padding(.vertical, 2)
                    Label("Routines", systemImage: "clock").tag(SidebarItem.routines).padding(.vertical, 2)
                    Label("Activity", systemImage: "list.bullet.rectangle").tag(SidebarItem.activity).padding(.vertical, 2)
                    Label("Monitors", systemImage: "waveform.path.ecg").badge(Mind.shared.findings.filter { $0.severity != .note }.count).tag(SidebarItem.monitors).padding(.vertical, 2)
                }

                if !library.conversations.isEmpty || !queue.jobs.isEmpty {
                    Section("Library") {
                        ForEach(library.conversations) { job in
                            ConversationRow(job: job)
                                .tag(SidebarItem.conversation(job.id))
                                .contextMenu { Button("Remove", role: .destructive) { library.remove(job) } }
                        }
                        ForEach(queue.jobs) { job in
                            JobRow(job: job)
                                .tag(SidebarItem.job(job.id))
                                .contextMenu {
                                    Button("Remove", role: .destructive) { queue.remove(job) }.disabled(job.state == .running)
                                }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
        } detail: {
            detail
                .toolbar {
                    if let back { ToolbarItem(placement: .navigation) { Button { navigation.selection = back } label: { Label("Back", systemImage: "chevron.left") }.help("Back to the list") } }
                }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { composer.attach(FilePicker.choose()) ; navigation.selection = .assistant } label: {
                    Label("Attach", systemImage: "paperclip")
                }
                .help("Attach files or a folder to your next message")
            }
            // Transcripts are kept between launches, so this deletes them: only where they are shown, and never in one click.
            if case .job = navigation.selection, queue.jobs.contains(where: { $0.state != .queued && $0.state != .running }) {
                ToolbarItem {
                    Button { confirmingClear = true } label: { Label("Clear Finished", systemImage: "trash") }
                        .help("Remove finished transcriptions from the Library")
                }
            }
        }
        .confirmationDialog("Delete every finished transcription?", isPresented: $confirmingClear) {
            Button("Delete All", role: .destructive) { queue.clearFinished(); navigation.selection = .assistant }
        } message: { Text("This cannot be undone.") }
        .frame(minWidth: 780, minHeight: 500)
        .dropDestination(for: URL.self) { urls, _ in
            composer.attach(urls)
            navigation.selection = .assistant
            return !urls.isEmpty
        }
    }

    private var back: SidebarItem? {
        switch navigation.selection {
        case .material: .materials
        case .installed: .apps
        default: nil
        }
    }

    /// Before a task goes away: do not stay on its page.
    private func leave(_ task: VoiceTask) { if navigation.selection == .task(task.number) { navigation.selection = .assistant } }

    @ViewBuilder
    private var detail: some View {
        switch navigation.selection ?? .assistant {
        case .assistant:
            AssistantView()
        case .materials:
            MaterialsView()
        case .material(let id):
            MaterialPage(id: id).id(id)
        case .apps:
            AppsView()
        case .monitors:
            MonitorsView()
        case .memory:
            MemoryView()
        case .routines:
            RoutinesView()
        case .activity:
            ActivityView()
        case .history:
            HistoryView()
        case .task(let number):
            if number == 0 { AssistantView().environment(taskCenter.conductor) }
            else if let task = taskCenter.task(number) { AssistantView(task: task).environment(task.session).id(number) } else { AssistantView() }
        case .installed(let id):
            if let info = extensions.extensions.first(where: { $0.id == id }) { ExtensionDetailView(info: info) } else { AssistantView() }
        case .conversation(let id):
            if let job = library.conversations.first(where: { $0.id == id }) { ConversationView(job: job) } else { AssistantView() }
        case .job(let id):
            if let job = queue.jobs.first(where: { $0.id == id }) { TranscriptView(job: job) } else { AssistantView() }
        }
    }
}

struct ConversationRow: View {
    let job: ConversationJob

    var body: some View {
        HStack(spacing: 10) {
            icon.frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(job.title).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var icon: some View {
        switch job.state {
        case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
        case .loading, .transcribing: ProgressView().controlSize(.small)
        case .ready: Image(systemName: "bubble.left.and.text.bubble.right").foregroundStyle(.tint)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private var subtitle: String {
        switch job.state {
        case .queued: String(localized: "Waiting")
        case .loading: String(localized: "Reading export…")
        case .transcribing(let done, let total): String(localized: "Transcribing \(done + 1) of \(total)")
        case .ready: String(localized: "\(job.chat?.messages.count ?? 0) messages")
        case .failed(let message): message
        }
    }
}

struct TranscriptView: View {
    let job: TranscriptionJob

    var body: some View {
        Group {
            switch job.state {
            case .queued:
                ContentUnavailableView("Waiting in Queue", systemImage: "clock", description: Text(job.title))
            case .running:
                VStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    Text("Transcribing with \(job.engineName)…").foregroundStyle(.secondary)
                    Text("The first run may download a model.").font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView("Transcription Failed", systemImage: "exclamationmark.triangle", description: Text(message))
            case .finished:
                transcript
            }
        }
        .navigationTitle(job.title)
        .navigationSubtitle(job.engineName)
        .toolbar {
            ToolbarItemGroup {
                Button { copy() } label: { Label("Copy", systemImage: "doc.on.doc") }
                    .help("Copy the transcript")
                    .disabled(job.state != .finished)
                Menu {
                    ForEach(OutputFormat.allCases) { format in
                        Button(".\(format.fileExtension)") { export(format) }
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export as text or subtitles")
                .disabled(job.state != .finished)
            }
        }
    }

    private var transcript: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(Array(job.segments.enumerated()), id: \.offset) { _, segment in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(segment.startLabel)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .trailing)
                        Text(segment.text).textSelection(.enabled)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(job.fullText, forType: .string)
    }

    private func export(_ format: OutputFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(job.title).\(format.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? format.render(job.segments).write(to: url, atomically: true, encoding: .utf8)
    }
}

struct ExtensionRow: View {
    let info: ExtensionInfo

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: info.isValid ? (info.manifest?.icon ?? "square.grid.2x2") : "exclamationmark.triangle.fill")
                .foregroundStyle(info.isValid ? AnyShapeStyle(.tint) : AnyShapeStyle(.orange)).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(info.displayName).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        guard let m = info.manifest else { return String(localized: "Needs fixes") }
        var parts: [String] = []
        if let w = m.windows?.count, w > 0 { parts.append(w == 1 ? String(localized: "1 window") : String(localized: "\(w) windows")) }
        if let t = m.tools?.count, t > 0 { parts.append(t == 1 ? String(localized: "1 tool") : String(localized: "\(t) tools")) }
        return parts.isEmpty ? String(localized: "Extension") : parts.joined(separator: " · ")
    }
}


/// One spoken task in the sidebar: a number, what was asked, and what it is doing now.
struct TaskRow: View {
    let task: VoiceTask

    private var symbol: String? {
        switch task.state {
        case "finished": "checkmark"
        case "failed": "exclamationmark"
        case "interrupted", "stopped": "pause.fill"
        case "waiting_for_approval": "hand.raised.fill"
        case "queued": "clock"
        default: nil
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 2)
                if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary) }
                else if task.isRunning { ProgressView().controlSize(.small) }
                else { Text("\(task.number)").font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
            }
            .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(task.title).lineLimit(1)
                Text(task.line).font(.caption).foregroundStyle(["failed", "waiting_for_approval"].contains(task.state) ? Color.orange : Color.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if task.isRunning, let progress = task.session.trail.current?.hasPlan == true ? task.progress : nil {
                Text("\(progress.done)/\(progress.total)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            }
            TaskButton(task: task)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }
}

/// The one thing to do with a task from a list: stop it while it works, go on with it when it was cut off.
struct TaskButton: View {
    let task: VoiceTask

    var body: some View {
        if task.isActive {
            Button { task.stop() } label: { Image(systemName: "stop.circle") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel("Stop")
                .help(task.isQueued ? String(localized: "Remove from the queue") : String(localized: "Stop this task"))
        } else if task.canContinue {
            Button { AppModel.companion.tasks.resume(task) } label: { Image(systemName: "play.circle") }
                .buttonStyle(.borderless).foregroundStyle(.tint).accessibilityLabel("Continue").help("Continue this task")
        }
    }
}
