import SwiftUI
import AssistantCore

struct ConversationView: View {
    let job: ConversationJob

    var body: some View {
        Group {
            switch job.state {
            case .queued, .loading:
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large)
                    Text("Reading export…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView("Import Failed", systemImage: "exclamationmark.triangle", description: Text(message))
            case .transcribing, .ready:
                if let timeline = job.timeline { TimelineList(timeline: timeline, header: AnyView(header(timeline))) }
            }
        }
        .navigationTitle(job.title)
        .navigationSubtitle(job.engineName)
        .toolbar {
            ToolbarItem {
                Menu {
                    ForEach(TimelineFormat.allCases) { format in
                        Button("\(format.displayName) (.\(format.fileExtension))") { Exporter.save(job, format: format) }
                    }
                    Divider()
                    Button("All Formats to Folder…") { Exporter.saveAll(job) }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export the timeline")
                .disabled(job.state != .ready)
            }
        }
    }

    @ViewBuilder
    private func header(_ timeline: Timeline) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(timeline.title).font(.title2.weight(.semibold))
            Text(summary(timeline)).font(.callout).foregroundStyle(.secondary)
            if case .transcribing(let done, let total) = job.state {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                    Text("Transcribing audio \(done + 1) of \(total)").font(.caption).foregroundStyle(.secondary)
                }
            } else if !job.failures.isEmpty {
                Label("\(job.failures.count) audio files could not be transcribed", systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.bottom, 8)
    }

    private func summary(_ timeline: Timeline) -> String {
        var parts = [String(localized: "\(timeline.entries.count) messages")]
        if timeline.participants.count > 0 { parts.append(timeline.participants.prefix(3).joined(separator: ", ") + (timeline.participants.count > 3 ? " +\(timeline.participants.count - 3)" : "")) }
        if let p = timeline.period {
            parts.append("\(p.lowerBound.formatted(date: .abbreviated, time: .omitted)) – \(p.upperBound.formatted(date: .abbreviated, time: .omitted))")
        }
        return parts.joined(separator: " · ")
    }
}

private struct TimelineList: View {
    let timeline: Timeline
    let header: AnyView

    private var days: [(day: Date, entries: [(Int, TimelineEntry)])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: Array(timeline.entries.enumerated()), by: { calendar.startOfDay(for: $0.element.timestamp) })
        return grouped.keys.sorted().map { day in (day, grouped[day]!.map { ($0.offset, $0.element) }) }
    }

    private func color(for sender: String?) -> Color {
        let palette: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .indigo, .mint]
        guard let sender, let index = timeline.participants.firstIndex(of: sender) else { return .secondary }
        return palette[index % palette.count]
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                header.padding(.horizontal, 24).padding(.top, 20)
                ForEach(days, id: \.day) { group in
                    Section {
                        ForEach(group.entries, id: \.0) { _, entry in
                            EntryRow(entry: entry, tint: color(for: entry.sender))
                        }
                    } header: {
                        Text(group.day.formatted(date: .complete, time: .omitted))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                }
            }
            .padding(.bottom, 24)
        }
    }
}

private struct EntryRow: View {
    let entry: TimelineEntry
    let tint: Color

    var body: some View {
        if entry.sender == nil {
            Text(entry.text)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(entry.timestamp.formatted(date: .omitted, time: .shortened))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 64, alignment: .trailing)
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.sender ?? "").font(.caption.weight(.semibold)).foregroundStyle(tint)
                    if let attachment = entry.attachment { AttachmentChip(attachment: attachment, duration: entry.mediaDuration) }
                    if !entry.text.isEmpty { Text(entry.text).textSelection(.enabled) }
                    if let transcript = entry.transcriptText {
                        Text(transcript)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(.leading, 10)
                            .overlay(alignment: .leading) { Capsule().fill(tint.opacity(0.4)).frame(width: 2) }
                    }
                    if let error = entry.transcriptionError {
                        Label(error, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                    }
                    if let description = entry.imageDescription {
                        Text(description).font(.callout).foregroundStyle(.secondary).italic()
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 6)
        }
    }
}

private struct AttachmentChip: View {
    let attachment: ChatAttachment
    let duration: TimeInterval?

    private var symbol: String {
        switch attachment.kind {
        case .audio: "waveform"
        case .video: "video"
        case .image: "photo"
        case .sticker: "face.smiling"
        case .document: "doc"
        case .omitted: "eye.slash"
        case .other: "paperclip"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).imageScale(.small)
            Text(attachment.fileName ?? String(localized: "Media not included in export")).lineLimit(1).truncationMode(.middle)
            if let duration { Text(String(format: "%d:%02d", Int(duration) / 60, Int(duration) % 60)).monospacedDigit() }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

enum Exporter {
    @MainActor
    static func save(_ job: ConversationJob, format: TimelineFormat) {
        guard let timeline = job.timeline else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(job.title).\(format.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? format.render(timeline).write(to: url, atomically: true, encoding: .utf8)
    }

    @MainActor
    static func saveAll(_ job: ConversationJob) {
        guard let timeline = job.timeline else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Export Here")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        for format in TimelineFormat.allCases {
            try? format.render(timeline).write(to: folder.appendingPathComponent("\(job.title).\(format.fileExtension)"), atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }
}
