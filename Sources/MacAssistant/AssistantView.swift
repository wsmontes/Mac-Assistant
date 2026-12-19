import AppKit
import AssistantCore
import SwiftUI
import UserNotifications

struct AssistantView: View {
    /// The background task this conversation belongs to, or nil for the chat.
    var task: VoiceTask?
    @Environment(AgentSession.self) private var agent
    @Environment(Composer.self) private var composer
    @AppStorage(DefaultsKey.agentModel) private var preferredModel = ""
    @AppStorage(DefaultsKey.agentMode) private var mode = ""
    @AppStorage("linearChat") private var linearChat = false
    @State private var isTargeted = false
    @State private var confirmingNewChat = false
    @State private var notificationStatus: UNAuthorizationStatus = .authorized
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            banner
            if agent.entries.isEmpty { AssistantHome() } else if linearChat || agent.trail.turns.isEmpty { transcript } else { TrailView() }
            if let task, !task.isActive { TaskEndBar(task: task) }
            ComposerBar(task: task)
        }
        .task { notificationStatus = await Notifier.authorization() }
        .navigationTitle(task.map { $0.displayTitle } ?? String(localized: "Assistant"))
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
                    .help(linearChat ? String(localized: "Show the conversation as a trail") : String(localized: "Show the conversation as a plain list"))
                // A task's conversation belongs to the task: starting over here would erase it.
                if task == nil {
                    Button { if agent.isBusy { confirmingNewChat = true } else { agent.newChat() } } label: { Label("New Chat", systemImage: "square.and.pencil") }
                        .help("Start a new chat").keyboardShortcut("n").disabled(agent.entries.isEmpty)
                }
            }
        }
        .confirmationDialog("Stop what I’m doing and start a new chat?", isPresented: $confirmingNewChat) {
            Button("Stop and Start New Chat", role: .destructive) { agent.newChat() }
        } message: { Text("To keep long work going while you chat, send it to the background.") }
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
        } else if mode.isEmpty {
            FreedomQuestion().padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading).background(Color.accentColor.opacity(0.07))
        } else if notificationStatus == .denied || notificationStatus == .notDetermined {
            HStack(spacing: 10) {
                Image(systemName: "bell.slash.fill").foregroundStyle(.orange)
                Text(notificationStatus == .denied
                     ? String(localized: "Notifications are off, so I can’t tell you when I need approval or finish something while you’re elsewhere.")
                     : String(localized: "Notifications aren’t set up yet, so I can’t reach you when you’re in another app.")).font(.callout)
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
    private let mind = Mind.shared

    private var apps: [ExtensionInfo] { extensions.extensions.filter { $0.isValid && $0.manifest?.windows?.isEmpty == false } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                PageHeader(title: LocalizedStringKey(greeting()), subtitle: subtitle)
                if queue.isRunning || library.current != nil { working }
                suggestions
                if !mind.library.isEmpty { recent }
                if !apps.isEmpty { appRow }
            }
            .frame(maxWidth: 800).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
        .task { await mind.suggest() }
    }

    private var subtitle: LocalizedStringKey { mind.suggestions.isEmpty ? "What should we work on?" : "Here is what I would look at next." }

    // MARK: What to do next

    @ViewBuilder private var suggestions: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !mind.suggestions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(mind.suggestions) { item in
                        SuggestionRow(suggestion: item, use: { composer.text = item.prompt }, dismiss: { withAnimation(.easeOut(duration: 0.2)) { mind.dismiss(item) } })
                        if item.id != mind.suggestions.last?.id { Divider().padding(.leading, 60) }
                    }
                }
                .surface(padding: 0)
                HStack(spacing: 8) {
                    Button { Task { await mind.suggest(force: true) } } label: { Label("Other ideas", systemImage: "arrow.clockwise") }.buttonStyle(.borderless).disabled(mind.thinking)
                    if mind.thinking { ProgressView().controlSize(.mini) }
                }
                .font(.caption).foregroundStyle(.secondary)
            } else if mind.thinking {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Looking at what you have going on…").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading).surface()
            } else if mind.library.isEmpty { firstSteps }
            if mind.folderNames == nil { folderQuestion }
        }
    }

    /// For someone I do not know yet: one open invitation instead of a menu.
    private var firstSteps: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tell me what you are working on").font(.title3.weight(.medium))
            Text("A report, a trip, a decision, a pile of files. The more we do together, the better I know what to suggest here.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Start") { composer.text = String(localized: "I’m working on ") }.padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading).surface(padding: 18)
    }

    private var folderQuestion: some View {
        HStack(alignment: .top, spacing: 14) {
            IconTile(symbol: "folder", size: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text("May I look at the names of your recent files?").font(.body.weight(.medium))
                Text("It helps me notice your projects. I read only names and dates in Documents, Desktop and Downloads, never what is inside. A few times a day the recent names go to the AI model you already use.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Allow") { mind.setFolders(["Documents", "Desktop", "Downloads"]) }.buttonStyle(.borderedProminent)
                    Button("Only Documents") { mind.setFolders(["Documents"]) }
                    Button("No, Thanks") { mind.setFolders([]) }
                }
                .controlSize(.small).padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .surface()
    }

    // MARK: What there is

    private var recent: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("Recent materials") { navigation.selection = .materials }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: 4), spacing: 16) {
                ForEach(mind.library.prefix(4)) { item in MaterialTile(material: item) { navigation.selection = .material(item.id) } }
            }
        }
    }

    private func heading(_ title: LocalizedStringKey, all: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            Spacer()
            Button("See All", action: all).buttonStyle(.borderless).font(.callout)
        }
    }

    private var appRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Your apps") { navigation.selection = .apps }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10)], spacing: 10) {
                ForEach(apps.prefix(8)) { info in
                    Button { extensions.openWindow(extensionID: info.id) } label: {
                        HStack(spacing: 10) {
                            IconTile(symbol: info.manifest?.icon ?? "square.grid.2x2", size: 30)
                            Text(info.displayName).font(.callout).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .surface(padding: 8).contentShape(Rectangle())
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

private struct SuggestionRow: View {
    let suggestion: Suggestion
    let use: () -> Void
    let dismiss: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Button(action: use) {
                HStack(spacing: 14) {
                    IconTile(symbol: suggestion.symbol, size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(suggestion.title).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                        if !suggestion.reason.isEmpty { Text(suggestion.reason).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading) }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Puts the request in the message, for you to read and send")
            Button(action: dismiss) { Image(systemName: "xmark").font(.caption) }
                .buttonStyle(.borderless).foregroundStyle(.tertiary).opacity(hovering ? 1 : 0.4).help("Not useful. I won’t offer it again.").accessibilityLabel("Not useful")
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .background(hovering ? AnyShapeStyle(.quaternary.opacity(0.3)) : AnyShapeStyle(.clear))
        .onHover { hovering = $0 }
    }
}

// MARK: - Composer

struct ComposerBar: View {
    var task: VoiceTask?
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
                    .onSubmit(send)
                if working {
                    Button { if let task { task.stop() } else { agent.cancel() } } label: { Image(systemName: "stop.circle.fill").font(.title2) }
                        .buttonStyle(.borderless).help("Stop").accessibilityLabel("Stop")
                }
                if task == nil {
                    Button { composer.sendToBackground() } label: { Image(systemName: "square.stack.3d.up").font(.title3) }
                        .buttonStyle(.borderless).keyboardShortcut(.return, modifiers: .command).disabled(!composer.canSend).padding(.bottom, 2)
                        .help("Do this in the background (⌘↩)").accessibilityLabel("Do this in the background")
                }
                // While it works, sending changes its course, so the button is there as soon as something is written.
                if !working || composer.canSend {
                    Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .buttonStyle(.borderless).disabled(!composer.canSend)
                        .help(working ? String(localized: "Change what it is doing") : String(localized: "Send")).accessibilityLabel("Send")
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

    private var working: Bool { agent.isBusy || task?.isQueued == true }

    private func send() {
        if let task { if let text = composer.take() { AppModel.companion.tasks.tell(task, text) } } else { composer.send(to: agent) }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Attach")
        if panel.runModal() == .OK { composer.attach(panel.urls) }
    }
}

/// Under a task that is over: how it ended, and what can be done with it.
private struct TaskEndBar: View {
    let task: VoiceTask
    @Environment(Navigation.self) private var navigation

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: task.canContinue ? "pause.circle.fill" : "checkmark.circle.fill").foregroundStyle(task.canContinue ? .orange : .green)
            Text(task.canContinue ? task.line : String(localized: "Done")).font(.callout).lineLimit(2)
            Spacer()
            if task.canContinue { Button("Continue") { AppModel.companion.tasks.resume(task) }.buttonStyle(.borderedProminent) }
            Button("Remove from List") { navigation.selection = .assistant; AppModel.companion.tasks.remove(task) }
                .help("Its conversation stays in the history")
        }
        .controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .frame(maxWidth: 760).padding(.horizontal, 24)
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
            RichTextView(text: entry.text)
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
                StopAskingButton(entry: entry)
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
        case "allow_once": String(localized: "Allow")
        case "allow_always": String(localized: "Allow for This Chat")
        case "reject_once": String(localized: "Deny")
        case "reject_always": String(localized: "Always Deny")
        default: option.name
        }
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
        let work = count == 1 ? String(localized: "Worked in 1 step") : String(localized: "Worked in \(count) steps")
        return failed > 0 ? work + ", " + String(localized: "\(failed) failed") : work
    }
}
