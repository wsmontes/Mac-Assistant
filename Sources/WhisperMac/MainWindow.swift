import SwiftUI
import WhisperMacCore

struct MainWindow: View {
    @Environment(JobQueue.self) private var queue
    @Environment(ConversationLibrary.self) private var library
    @Environment(Navigation.self) private var navigation
    @Environment(AgentSession.self) private var agent

    var body: some View {
        @Bindable var navigation = navigation
        NavigationSplitView {
            List(selection: $navigation.selection) {
                Label("Assistant", systemImage: "sparkles")
                    .badge(agent.entries.filter { $0.kind == .permission && $0.resolution == .pending }.count)
                    .tag(SidebarItem.assistant)
                    .padding(.vertical, 2)
                if !library.conversations.isEmpty {
                    Section("Conversations") {
                        ForEach(library.conversations) { job in
                            ConversationRow(job: job)
                                .tag(SidebarItem.conversation(job.id))
                                .contextMenu {
                                    Button("Remove", role: .destructive) { library.remove(job) }
                                }
                        }
                    }
                }
                if !queue.jobs.isEmpty {
                    Section("Transcriptions") {
                        ForEach(queue.jobs) { job in
                            JobRow(job: job)
                                .tag(SidebarItem.job(job.id))
                                .contextMenu {
                                    Button("Remove", role: .destructive) { queue.remove(job) }
                                        .disabled(job.state == .running)
                                }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
            .overlay {

            }
        } detail: {
            detail
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { AppModel.ingest(FilePicker.choose()) } label: {
                    Label("Add", systemImage: "plus")
                }
                .help("Add files, a WhatsApp export or a folder")
            }
            ToolbarItem {
                Button { queue.clearFinished() } label: {
                    Label("Clear Finished", systemImage: "trash")
                }
                .help("Remove finished transcriptions from the list")
                .disabled(!queue.jobs.contains { $0.state != .queued && $0.state != .running })
            }
        }
        .frame(minWidth: 720, minHeight: 440)
        .dropDestination(for: URL.self) { urls, _ in
            AppModel.ingest(urls)
            return !urls.isEmpty
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch navigation.selection {
        case .assistant:
            AssistantView()
        case .conversation(let id):
            if let job = library.conversations.first(where: { $0.id == id }) { ConversationView(job: job) } else { placeholder }
        case .job(let id):
            if let job = queue.jobs.first(where: { $0.id == id }) { TranscriptView(job: job) } else { placeholder }
        case nil:
            placeholder
        }
    }

    private var placeholder: some View {
        ContentUnavailableView {
            Label("Select an Item", systemImage: "text.alignleft")
        } description: {
            Text("Press ⌘O or drop files to start.")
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
        case .queued: "Waiting"
        case .loading: "Reading export…"
        case .transcribing(let done, let total): "Transcribing \(done + 1) of \(total)"
        case .ready: "\(job.chat?.messages.count ?? 0) messages"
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
