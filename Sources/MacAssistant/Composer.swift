import AppKit
import AssistantCore
import Observation
import SwiftUI

/// The message being written, shared by the popover, the quick panel and the main window.
@MainActor @Observable
final class Composer {
    var text = ""
    var attachments: [URL] = []

    var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty }

    func attach(_ urls: [URL]) {
        for url in urls where url.isFileURL && !attachments.contains(url) { attachments.append(url) }
    }

    func remove(_ url: URL) { attachments.removeAll { $0 == url } }

    func send(to agent: AgentSession) {
        guard let prompt = take() else { return }
        AppModel.lastSend = Date()
        // Sending while the assistant works redirects it, the same as saying "actually…" out loud.
        agent.send(prompt, steer: true)
    }

    /// Hands the message over as a task of its own, so the chat stays free.
    func sendToBackground() {
        guard let prompt = take() else { return }
        if let problem = AppModel.companion.tasks.start(prompt) {
            text = prompt
            Notifier.post(id: UUID(), heading: String(localized: "The task could not start"), body: problem)
        }
    }

    /// The message as it goes out, or nil when there is none. Leaves the field empty.
    func take() -> String? {
        guard canSend else { return nil }
        var prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if prompt.isEmpty { prompt = String(localized: "Look at what I attached and tell me what you can do with it.") }
        if !attachments.isEmpty { prompt += "\n\nAttached:\n" + attachments.map { "- \($0.path)" }.joined(separator: "\n") }
        text = ""
        attachments = []
        return prompt
    }

    /// The direct route for audio, video, folders and WhatsApp exports: queue them for transcription.
    func transcribeAttachments() {
        guard !attachments.isEmpty else { return }
        AppModel.ingest(attachments)
        attachments = []
    }
}

/// Files waiting to be sent with the message.
struct AttachmentChips: View {
    @Environment(Composer.self) private var composer

    var body: some View {
        if !composer.attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(composer.attachments, id: \.self) { url in
                        HStack(spacing: 5) {
                            Image(systemName: icon(for: url)).imageScale(.small).foregroundStyle(.secondary)
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
                            Button { composer.remove(url) } label: { Image(systemName: "xmark.circle.fill").imageScale(.small) }
                                .buttonStyle(.plain).foregroundStyle(.tertiary).help("Remove")
                        }
                        .font(.callout)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                    Button("Transcribe") { composer.transcribeAttachments() }
                        .controlSize(.small).buttonStyle(.bordered).help("Skip the chat and just transcribe these")
                }
            }
        }
    }

    private func icon(for url: URL) -> String {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if isDirectory.boolValue { return "folder" }
        return FolderScannerBridge.isMedia(url) ? "waveform" : "doc"
    }
}

enum FolderScannerBridge {
    static func isMedia(_ url: URL) -> Bool { FolderScanner.isMedia(url) }
}

/// The approval mode as a compact control, with the Guided rules in a popover.
struct PolicyPill: View {
    @AppStorage(DefaultsKey.agentMode) private var modeRaw = ApprovalMode.askEach.rawValue
    @AppStorage(DefaultsKey.agentInstructions) private var instructions = ""
    @AppStorage(DefaultsKey.agentFolder) private var folder = ""
    @AppStorage(DefaultsKey.agentNeverDelete) private var neverDelete = true
    @AppStorage(DefaultsKey.agentAutoReads) private var autoReads = true
    @State private var showRules = false

    private var mode: ApprovalMode { ApprovalMode(rawValue: modeRaw) ?? .askEach }

    var body: some View {
        Menu {
            ForEach(ApprovalMode.allCases) { option in
                Button {
                    AgentSettings.setMode(option)
                    if option == .guided { showRules = true }
                } label: {
                    if option == mode { Label(option.displayName, systemImage: "checkmark") } else { Text(option.displayName) }
                }
            }
            if mode == .guided { Divider(); Button("Rules…") { showRules = true } }
        } label: {
            Pill(title: mode.displayName, symbol: mode.symbol, tint: mode.asksNothing ? .orange : .secondary)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(mode.explanation)
        .popover(isPresented: $showRules, arrowEdge: .top) { rules }
    }

    private func apply() { AgentSettings.applyPolicy() }

    private var rules: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rules").font(.headline)
            TextField("In your own words, for example “only work in my Projects folder and never delete anything”",
                      text: $instructions, axis: .vertical)
                .lineLimit(2...5).textFieldStyle(.roundedBorder)
                .onChange(of: instructions) { apply() }
            HStack {
                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
                    panel.prompt = String(localized: "Work Here")
                    if panel.runModal() == .OK, let url = panel.url { folder = url.path; apply() }
                } label: {
                    Label(folder.isEmpty ? String(localized: "Choose Work Folder…") : (folder as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                }
                if !folder.isEmpty { Button("Clear") { folder = ""; apply() }.buttonStyle(.borderless) }
            }
            Toggle("Never delete or overwrite", isOn: $neverDelete).onChange(of: neverDelete) { apply() }
            Text("Checked on every action. Shell commands are checked on the paths they mention, so this is a safeguard, not a sandbox.")
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(width: 380)
    }
}
