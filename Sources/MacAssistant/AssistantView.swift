import AppKit
import AssistantCore
import SwiftUI
import UserNotifications

struct AssistantView: View {
    @Environment(AgentSession.self) private var agent
    @Environment(Composer.self) private var composer
    @AppStorage(DefaultsKey.agentModel) private var preferredModel = ""
    @AppStorage("linearChat") private var linearChat = false
    @State private var isTargeted = false
    @State private var notificationStatus: UNAuthorizationStatus = .authorized
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            banner
            if agent.entries.isEmpty { AssistantHome() } else if linearChat || agent.trail.turns.isEmpty { transcript } else { TrailView() }
            ComposerBar()
        }
        .task { notificationStatus = await Notifier.authorization() }
        .navigationTitle("Assistant")
        .navigationSubtitle(agent.currentModel.map { $0.split(separator: "/").last.map(String.init) ?? $0 } ?? "")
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
                Toggle(isOn: $linearChat) { Label("Linear", systemImage: "list.bullet") }
                    .help(linearChat ? "Show the conversation as a trail" : "Show the conversation as a plain list")
                Button { agent.newChat() } label: { Label("New Chat", systemImage: "square.and.pencil") }
                    .help("Start a new chat").keyboardShortcut("n").disabled(agent.entries.isEmpty)
            }
        }
        .overlay { if isTargeted { dropHint } }
        .dropDestination(for: URL.self) { urls, _ in
            composer.attach(urls)
            return !urls.isEmpty
        } isTargeted: { isTargeted = $0 }
        .animation(.easeOut(duration: 0.15), value: isTargeted)
    }

    @ViewBuilder private var banner: some View {
        if AgentSettings.ompURL == nil {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text("The assistant’s engine (OMP) is missing. Installing Mac Assistant again brings it back.").font(.callout)
                Spacer()
                Button("Download…") { NSWorkspace.shared.open(URL(string: "https://github.com/wsmontes/Mac-Assistant/releases/latest")!) }.controlSize(.small)
                SettingsLink { Text("Set Location…") }.controlSize(.small)
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.orange.opacity(0.09))
        } else if !AgentSettings.hasAccount {
            HStack(spacing: 10) {
                Image(systemName: "key.fill").foregroundStyle(.orange)
                Text("Add your DeepSeek key and I’ll set up the rest.").font(.callout)
                Spacer()
                Button("Set Up…") { openWindow(id: "setup"); NSApp.activate(ignoringOtherApps: true) }.controlSize(.small)
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.orange.opacity(0.09))
        } else if notificationStatus == .denied || notificationStatus == .notDetermined {
            HStack(spacing: 10) {
                Image(systemName: "bell.slash.fill").foregroundStyle(.orange)
                Text(notificationStatus == .denied
                     ? "Notifications are off, so I can’t tell you when I need approval or finish something while you’re elsewhere."
                     : "Notifications aren’t set up yet, so I can’t reach you when you’re in another app.").font(.callout)
                Spacer()
                if notificationStatus == .denied {
                    Button("Turn On…") { NSWorkspace.shared.open(Notifier.settingsURL) }.controlSize(.small)
                } else {
                    Button("Set Up…") { openWindow(id: "setup"); NSApp.activate(ignoringOtherApps: true) }.controlSize(.small)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.orange.opacity(0.09))
        } else if case .failed(let message) = agent.connectionState {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text(message).font(.callout).lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.orange.opacity(0.09))
        }
    }

    private var dropHint: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
            .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay { Label("Drop to add to your message", systemImage: "paperclip").font(.title3.weight(.medium)).foregroundStyle(.tint) }
            .padding(14).allowsHitTesting(false).transition(.opacity)
    }

    // MARK: Transcript

    private enum Block: Identifiable {
        case entry(AgentEntry)
        case steps([AgentEntry])
        var id: UUID {
            switch self {
            case .entry(let e): e.id
            case .steps(let s): s[0].id
            }
        }
    }

    /// Consecutive tool calls fold into one quiet "worked in N steps" row.
    private var blocks: [Block] {
        var result: [Block] = []
        var run: [AgentEntry] = []
        func flush() { if !run.isEmpty { result.append(.steps(run)); run = [] } }
        for entry in agent.entries {
            if entry.kind == .tool { run.append(entry) } else { flush(); result.append(.entry(entry)) }
        }
        flush()
        return result
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(blocks) { block in
                        switch block {
                        case .entry(let entry): MessageView(entry: entry)
                        case .steps(let steps): StepsView(steps: steps)
                        }
                    }
                    if agent.isBusy && !(agent.entries.last.map { $0.kind == .tool || $0.kind == .assistant } ?? false) {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Thinking…").foregroundStyle(.secondary) }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: 760).frame(maxWidth: .infinity)
                .padding(.horizontal, 24).padding(.vertical, 20)
            }
            .onChange(of: agent.entries.count) { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom") } }
            .onChange(of: agent.entries.last?.text) { proxy.scrollTo("bottom") }
        }
    }
}

// MARK: - Home

private struct AssistantHome: View {
    @Environment(Composer.self) private var composer
    @Environment(ExtensionHost.self) private var extensions
    @Environment(JobQueue.self) private var queue
    @Environment(ConversationLibrary.self) private var library
    @Environment(Navigation.self) private var navigation

    private struct Idea: Identifiable { let id = UUID(); let symbol: String; let title: String; let detail: String; let start: String }
    private let ideas = [
        Idea(symbol: "hammer", title: "Build a window", detail: "Describe a small tool and it appears here.", start: "Build me a small window that "),
        Idea(symbol: "clock", title: "Set up a routine", detail: "A daily briefing, a reminder, a folder check.", start: "Every weekday at 8, give me a short briefing about "),
        Idea(symbol: "folder.badge.gearshape", title: "Organize files", detail: "Sort, rename or clean up a folder.", start: "Help me organize the files in "),
        Idea(symbol: "waveform", title: "Transcribe recordings", detail: "Audio, video or a whole folder.", start: "Transcribe the recordings in "),
        Idea(symbol: "bubble.left.and.text.bubble.right", title: "Read a WhatsApp chat", detail: "Build a timeline or summarize it.", start: "Summarize the WhatsApp export in "),
        Idea(symbol: "brain", title: "Remember something", detail: "Preferences, people, projects.", start: "Remember that "),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                HStack(spacing: 14) {
                    IconTile(symbol: "sparkle", size: 52)
                    PageHeader(title: greeting(), subtitle: "What should we work on?")
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
                    ForEach(ideas) { idea in
                        Button { composer.text = idea.start } label: {
                            HStack(spacing: 12) {
                                IconTile(symbol: idea.symbol, size: 34)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(idea.title).font(.body.weight(.medium))
                                    Text(idea.detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                                }
                                Spacer(minLength: 0)
                            }
                            .surface(padding: 12).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                if !extensions.extensions.isEmpty { apps }
                if queue.isRunning || library.current != nil { working }
            }
            .frame(maxWidth: 760).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
    }

    private var apps: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Your apps").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 12) {
                ForEach(extensions.extensions.filter(\.isValid)) { info in
                    Button { extensions.openWindow(extensionID: info.id) } label: {
                        VStack(spacing: 8) {
                            IconTile(symbol: info.manifest?.icon ?? "square.grid.2x2", size: 46)
                            Text(info.displayName).font(.callout).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 10).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var working: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("In progress").font(.headline)
            VStack(spacing: 0) {
                if let chat = library.current {
                    Button { navigation.selection = .conversation(chat.id) } label: { ConversationRow(job: chat).padding(10) }.buttonStyle(.plain)
                }
                if let job = queue.current {
                    Button { navigation.selection = .job(job.id) } label: { JobRow(job: job).padding(10) }.buttonStyle(.plain)
                }
            }
            .surface(padding: 0)
        }
    }
}

// MARK: - Composer

struct ComposerBar: View {
    @Environment(AgentSession.self) private var agent
    @Environment(Composer.self) private var composer
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var composer = composer
        VStack(spacing: 8) {
            AttachmentChips()
            HStack(alignment: .bottom, spacing: 10) {
                Button(action: pickFiles) { Image(systemName: "paperclip").font(.title3) }
                    .buttonStyle(.borderless).help("Attach files or a folder").padding(.bottom, 2)
                TextField("Ask Mac Assistant…", text: $composer.text, axis: .vertical)
                    .lineLimit(1...8).textFieldStyle(.plain).font(.body).focused($focused)
                    .onSubmit { composer.send(to: agent) }
                if agent.isBusy {
                    Button { agent.cancel() } label: { Image(systemName: "stop.circle.fill").font(.title2) }
                        .buttonStyle(.borderless).help("Stop")
                } else {
                    Button { composer.send(to: agent) } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .buttonStyle(.borderless).help("Send").disabled(!composer.canSend)
                        .foregroundStyle(composer.canSend ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.primary.opacity(focused ? 0.18 : 0.08)))
            HStack {
                PolicyPill()
                Spacer()
                if case .starting = agent.connectionState {
                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Starting…").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .frame(maxWidth: 760).frame(maxWidth: .infinity)
        .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 14)
        .onAppear { focused = true }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.prompt = "Attach"
        if panel.runModal() == .OK { composer.attach(panel.urls) }
    }
}

// MARK: - Messages

struct MessageView: View {
    let entry: AgentEntry
    @Environment(AgentSession.self) private var agent

    var body: some View {
        switch entry.kind {
        case .user:
            let parts = entry.text.components(separatedBy: "\n\nAttached:\n")
            HStack {
                Spacer(minLength: 80)
                VStack(alignment: .trailing, spacing: 6) {
                    Text(parts[0]).textSelection(.enabled)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    if parts.count > 1 {
                        ForEach(parts[1].split(separator: "\n").map { String($0.dropFirst(2)) }, id: \.self) { path in
                            Label((path as NSString).lastPathComponent, systemImage: "paperclip").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        case .assistant:
            Text(markdown(entry.text)).textSelection(.enabled).lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading)
        case .permission:
            permission
        case .notice:
            Label(entry.text, systemImage: "hand.raised").font(.callout).foregroundStyle(.orange)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        case .tool:
            EmptyView()
        }
    }

    private var permission: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Needs your approval", systemImage: "hand.raised.fill").font(.callout.weight(.semibold)).foregroundStyle(.orange)
            Text(friendlyStep(entry.text)).font(.callout.monospaced()).textSelection(.enabled).lineLimit(6)
            if let reason = entry.status { Text(reason).font(.caption).foregroundStyle(.secondary) }
            switch entry.resolution {
            case .pending:
                HStack {
                    ForEach(entry.options) { option in
                        Button(label(option)) { agent.answer(entry, option: option) }
                            .buttonStyle(.bordered).tint(option.kind.hasPrefix("reject") ? .red : nil)
                            .accessibilityLabel(label(option))
                            .accessibilityHint(friendlyStep(entry.text))
                    }
                }
                .controlSize(.regular)
            case .allowed: Label("Allowed", systemImage: "checkmark").font(.caption).foregroundStyle(.green)
            case .denied: Label("Denied", systemImage: "xmark").font(.caption).foregroundStyle(.red)
            case .automatic: EmptyView()
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.orange.opacity(0.3)))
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

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// What the assistant did, folded away until you ask.
private struct StepsView: View {
    let steps: [AgentEntry]
    @State private var expanded = false

    private var running: Bool { steps.contains { $0.status != "completed" && $0.status != "failed" } }
    private var failed: Int { steps.filter { $0.status == "failed" }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() } } label: {
                HStack(spacing: 8) {
                    if running { ProgressView().controlSize(.mini) }
                    else { Image(systemName: failed > 0 ? "exclamationmark.circle" : "checkmark.circle").foregroundStyle(failed > 0 ? .orange : .secondary) }
                    Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(steps) { step in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: step.status == "failed" ? "xmark" : (step.status == "completed" ? "checkmark" : "ellipsis"))
                                .font(.caption2).foregroundStyle(step.status == "failed" ? .red : .secondary).frame(width: 12)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(friendlyStep(step.text)).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                                if step.status == "failed", let detail = step.detail { Text(detail).font(.caption).foregroundStyle(.red.opacity(0.8)).lineLimit(3) }
                            }
                        }
                    }
                }
                .padding(.leading, 26)
            }
        }
    }

    private var summary: String {
        if running, let last = steps.last { return friendlyStep(last.text) }
        let count = steps.count
        return failed > 0 ? "Worked in \(count) step\(count == 1 ? "" : "s"), \(failed) failed" : "Worked in \(count) step\(count == 1 ? "" : "s")"
    }
}
