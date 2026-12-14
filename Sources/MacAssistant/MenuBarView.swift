import SwiftUI
import AssistantCore

struct MenuBarView: View {
    @Environment(JobQueue.self) private var queue
    @Environment(ConversationLibrary.self) private var library
    @Environment(Navigation.self) private var navigation
    @Environment(\.openWindow) private var openWindow
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            header
            dropZone
            if !queue.jobs.isEmpty {
                Divider()
                recentJobs
            }
            Divider()
            footer
        }
        .frame(width: 340)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.circle.fill")
                .font(.title)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Mac Assistant").font(.headline)
                Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var statusText: String {
        if let chat = library.current {
            return "Importing “\(chat.title)”…"
        }
        if let current = queue.current {
            let waiting = queue.queuedCount
            return waiting > 0 ? "Transcribing “\(current.title)” · \(waiting) waiting" : "Transcribing “\(current.title)”…"
        }
        return "Ready"
    }

    private var dropZone: some View {
        VStack(spacing: 8) {
            Image(systemName: isTargeted ? "arrow.down.circle.fill" : "arrow.down.doc")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(isTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .contentTransition(.symbolEffect(.replace))
            Text("Drop audio, video, a WhatsApp export or a folder")
                .multilineTextAlignment(.center)
                .font(.callout)
            Button("Choose…") { AppModel.ingest(FilePicker.choose()) }
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isTargeted ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.quaternary.opacity(0.5)))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), style: StrokeStyle(lineWidth: 1, dash: isTargeted ? [] : [5, 4]))
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
        .animation(.easeOut(duration: 0.15), value: isTargeted)
        .dropDestination(for: URL.self) { urls, _ in
            AppModel.ingest(urls)
            return !urls.isEmpty
        } isTargeted: { isTargeted = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Drop zone for audio, video, WhatsApp exports and folders")
    }

    private var recentJobs: some View {
        VStack(spacing: 0) {
            ForEach(queue.jobs.prefix(4)) { job in
                Button {
                    navigation.selection = .job(job.id)
                    showMainWindow()
                } label: {
                    JobRow(job: job)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    private var footer: some View {
        HStack(spacing: 4) {
            Button("Open Mac Assistant", action: showMainWindow)
            Spacer()
            Button {
                let on = !AppModel.companion.voice.isListening
                try? AppModel.companion.config.set("voice.enabled", .bool(on))
                AppModel.companion.voice.syncWithConfig()
            } label: { Image(systemName: AppModel.companion.voice.isListening ? "mic.fill" : "mic.slash") }
                .help("Listen for the wake phrase")
                .accessibilityLabel("Toggle listening")
            SettingsLink { Image(systemName: "gearshape") }
                .help("Settings")
                .accessibilityLabel("Settings")
                .simultaneousGesture(TapGesture().onEnded { NSApp.activate(ignoringOtherApps: true) })
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .help("Quit Mac Assistant")
                .accessibilityLabel("Quit")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func showMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
