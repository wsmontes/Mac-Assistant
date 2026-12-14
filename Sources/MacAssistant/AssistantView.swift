import SwiftUI
import AssistantCore

struct AssistantView: View {
    @Environment(AgentSession.self) private var agent
    @AppStorage(DefaultsKey.agentMode) private var modeRaw = ApprovalMode.askEach.rawValue
    @AppStorage(DefaultsKey.agentInstructions) private var instructions = ""
    @AppStorage(DefaultsKey.agentFolder) private var folder = ""
    @AppStorage(DefaultsKey.agentNeverDelete) private var neverDelete = true
    @AppStorage(DefaultsKey.agentAutoReads) private var autoReads = true
    @AppStorage(DefaultsKey.agentModel) private var preferredModel = ""
    @State private var draft = ""

    private var mode: ApprovalMode { ApprovalMode(rawValue: modeRaw) ?? .askEach }
    private var signature: String { [modeRaw, instructions, folder, "\(neverDelete)", "\(autoReads)"].joined(separator: "\u{1F}") }

    var body: some View {
        VStack(spacing: 0) {
            policyBar
            Divider()
            transcript
            Divider()
            composer
        }
        .navigationTitle("Assistant")
        .navigationSubtitle(agent.currentModel ?? "")
        .toolbar {
            ToolbarItemGroup {
                if !agent.models.isEmpty {
                    Menu {
                        ForEach(agent.models) { model in
                            Button { preferredModel = model.id; agent.setModel(model.id) } label: {
                                if model.id == agent.currentModel { Label(model.name, systemImage: "checkmark") } else { Text(model.name) }
                            }
                        }
                    } label: { Label("Model", systemImage: "cpu") }
                    .help("Choose the model")
                }
                Button { agent.newChat() } label: { Label("New Chat", systemImage: "square.and.pencil") }
                    .help("Start a new chat")
                    .disabled(agent.entries.isEmpty)
            }
        }
        .onChange(of: signature) { AppModel.agent.policy = AgentSettings.policy() }
    }

    // MARK: Policy

    private var policyBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Approvals", selection: $modeRaw) {
                    ForEach(ApprovalMode.allCases) { Text($0.displayName).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
                Spacer()
                connectionBadge
            }
            switch mode {
            case .askEach:
                Toggle("Don’t ask before reading or searching", isOn: $autoReads).toggleStyle(.checkbox).font(.callout)
            case .guided:
                guidedEditor
            case .free:
                Label("Nothing asks for approval. The assistant is told to say what it will do before anything irreversible.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .animation(.easeOut(duration: 0.15), value: modeRaw)
    }

    private var guidedEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Rules in your own words, for example “only work on the Q3 folder and never delete anything”",
                      text: $instructions, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 14) {
                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
                    panel.prompt = "Work Here"
                    if panel.runModal() == .OK, let url = panel.url { folder = url.path }
                } label: {
                    Label(folder.isEmpty ? "Choose Work Folder…" : (folder as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                }
                .help("Actions outside this folder are refused")
                if !folder.isEmpty { Button("Clear") { folder = "" }.buttonStyle(.borderless) }
                Toggle("Never delete or overwrite", isOn: $neverDelete).toggleStyle(.checkbox)
                Spacer()
            }
            .font(.callout)
            Text("Folder and delete rules are checked on every action. Shell commands are checked on the paths they mention, so they are a safeguard, not a sandbox.")
                .font(.caption).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private var connectionBadge: some View {
        switch agent.connectionState {
        case .starting:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Starting…").font(.caption).foregroundStyle(.secondary) }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange).lineLimit(1)
        default:
            EmptyView()
        }
    }

    // MARK: Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if agent.entries.isEmpty {
                    emptyState
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(agent.entries) { entry in
                            EntryView(entry: entry).id(entry.id)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(20)
                }
            }
            .onChange(of: agent.entries.count) { withAnimation { proxy.scrollTo("bottom") } }
            .onChange(of: agent.entries.last?.text) { proxy.scrollTo("bottom") }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "sparkles").font(.system(size: 34, weight: .light)).foregroundStyle(.tint)
            Text("What should we work on?").font(.title3.weight(.semibold))
            VStack(spacing: 8) {
                ForEach(suggestions, id: \.self) { text in
                    Button { draft = text } label: {
                        Text(text).font(.callout).frame(maxWidth: 420, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity).padding(.top, 70)
    }

    private let suggestions = [
        "Build timelines in Markdown and HTML for every WhatsApp export in a folder",
        "Transcribe all the recordings in a folder to text and subtitles",
        "Summarise what was decided in a WhatsApp conversation",
    ]

    // MARK: Composer

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Button {
                let panel = NSOpenPanel()
                panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
                panel.prompt = "Add Path"
                if panel.runModal() == .OK { draft += (draft.isEmpty || draft.hasSuffix(" ") ? "" : " ") + panel.urls.map(\.path).joined(separator: " ") }
            } label: { Image(systemName: "paperclip").font(.title3) }
                .buttonStyle(.borderless)
                .help("Add a file or folder path to your message")
            TextField("Ask Mac Assistant to…", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onSubmit(send)
            if agent.isBusy {
                Button { agent.cancel() } label: { Image(systemName: "stop.circle.fill").font(.title) }
                    .buttonStyle(.borderless).help("Stop")
            } else {
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title) }
                    .buttonStyle(.borderless).help("Send")
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private func send() {
        agent.send(draft)
        draft = ""
    }
}

private struct EntryView: View {
    let entry: AgentEntry
    @Environment(AgentSession.self) private var agent

    var body: some View {
        switch entry.kind {
        case .user:
            HStack {
                Spacer(minLength: 60)
                Text(entry.text).textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        case .assistant:
            Text(markdown(entry.text)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        case .tool:
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(systemName: symbol(entry.toolKind)).foregroundStyle(.secondary).frame(width: 16)
                    Text(entry.text).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    Spacer(minLength: 0)
                    statusIcon
                }
                if entry.status == "failed", let detail = entry.detail {
                    Text(detail).font(.caption).foregroundStyle(.red.opacity(0.8)).padding(.leading, 24).lineLimit(3)
                }
            }
            .padding(.vertical, 2)
        case .permission:
            permissionCard
        case .notice:
            Label(entry.text, systemImage: "hand.raised").font(.caption).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var statusIcon: some View {
        switch entry.status {
        case "completed": Image(systemName: "checkmark").font(.caption).foregroundStyle(.green)
        case "failed": Image(systemName: "xmark").font(.caption).foregroundStyle(.red)
        default: ProgressView().controlSize(.mini)
        }
    }

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Approval needed", systemImage: "hand.raised.fill").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            Text(entry.text).font(.callout.monospaced()).textSelection(.enabled)
            if let reason = entry.status { Text(reason).font(.caption).foregroundStyle(.secondary) }
            switch entry.resolution {
            case .pending:
                HStack {
                    ForEach(entry.options) { option in
                        Button(label(option)) { agent.answer(entry, option: option) }
                            .buttonStyle(.bordered)
                            .tint(option.kind.hasPrefix("reject") ? .red : nil)
                    }
                }
                .controlSize(.small)
            case .allowed: Label("Allowed", systemImage: "checkmark").font(.caption).foregroundStyle(.green)
            case .denied: Label("Denied", systemImage: "xmark").font(.caption).foregroundStyle(.red)
            case .automatic: EmptyView()
            }
        }
        .padding(12)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.orange.opacity(0.35)))
    }

    private func label(_ option: PermissionOption) -> String {
        switch option.kind {
        case "allow_once": "Allow"
        case "allow_always": "Allow for This Chat"
        case "reject_once": "Deny"
        case "reject_always": "Always Deny"
        default: option.name
        }
    }

    private func symbol(_ kind: String?) -> String {
        switch kind {
        case "execute": "terminal"
        case "edit": "pencil"
        case "read": "doc.text"
        case "search": "magnifyingglass"
        case "delete": "trash"
        case "move": "arrow.right.doc.on.clipboard"
        case "fetch": "network"
        case "think": "brain"
        default: "wrench.and.screwdriver"
        }
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}
