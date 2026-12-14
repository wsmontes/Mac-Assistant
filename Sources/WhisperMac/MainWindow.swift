import SwiftUI
import WhisperMacCore

struct MainWindow: View {
    @Environment(JobQueue.self) private var queue

    var body: some View {
        @Bindable var queue = queue
        NavigationSplitView {
            List(selection: $queue.selection) {
                ForEach(queue.jobs) { job in
                    JobRow(job: job)
                        .tag(job.id)
                        .padding(.vertical, 2)
                        .contextMenu {
                            Button("Remove", role: .destructive) { queue.remove(job) }
                                .disabled(job.state == .running)
                        }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
            .overlay {
                if queue.jobs.isEmpty {
                    ContentUnavailableView {
                        Label("No Transcriptions", systemImage: "waveform")
                    } description: {
                        Text("Drop an audio or video file here.")
                    }
                }
            }
        } detail: {
            if let job = queue.jobs.first(where: { $0.id == queue.selection }) {
                TranscriptView(job: job)
            } else {
                ContentUnavailableView {
                    Label("Select a Transcription", systemImage: "text.alignleft")
                } description: {
                    Text("Press ⌘O or drop a file to start.")
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { queue.add(FilePicker.chooseMedia()) } label: {
                    Label("Add Files", systemImage: "plus")
                }
                .help("Add audio or video files")
            }
            ToolbarItem {
                Button { queue.clearFinished() } label: {
                    Label("Clear Finished", systemImage: "trash")
                }
                .help("Remove finished transcriptions from the list")
                .disabled(!queue.jobs.contains { $0.state != .queued && $0.state != .running })
            }
        }
        .frame(minWidth: 680, minHeight: 420)
        .dropDestination(for: URL.self) { urls, _ in
            queue.add(urls)
            return !urls.isEmpty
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
                        Text(segment.text)
                            .textSelection(.enabled)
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
