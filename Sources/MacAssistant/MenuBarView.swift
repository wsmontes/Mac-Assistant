import AppKit
import AssistantCore
import SwiftUI

/// The popover: ask, approve, jump into an app. Quick and quiet; the conversation lives in the main window.
struct MenuBarView: View {
    @Environment(AgentSession.self) private var agent
    @Environment(Composer.self) private var composer
    @Environment(ExtensionHost.self) private var extensions
    @Environment(JobQueue.self) private var queue
    @Environment(ConversationLibrary.self) private var library
    @Environment(Navigation.self) private var navigation
    @Environment(\.openWindow) private var openWindow
    @State private var isTargeted = false
    @AppStorage(DefaultsKey.agentMode) private var mode = ""
    @State private var speakReplies = AppModel.companion.config.bool("voice.speakReplies")
    @FocusState private var focused: Bool

    private var apps: [ExtensionInfo] { extensions.extensions.filter(\.isValid) }
    private let companion = AppModel.companion
    /// From the chat and from the tasks, so nothing waits out of sight.
    private var approvals: [AgentEntry] { agent.pendingApprovals + companion.tasks.tasks.flatMap(\.session.pendingApprovals) }
    private var activeTasks: [VoiceTask] { companion.tasks.tasks.filter(\.isActive) }
    private var lastTurn: ArraySlice<AgentEntry> {
        guard let index = agent.entries.lastIndex(where: { $0.kind == .user }) else { return [] }
        return agent.entries[index...]
    }
    private var answer: String? { lastTurn.last { $0.kind == .assistant }?.text }
    private var stepCount: Int { lastTurn.filter { $0.kind == .tool }.count }
    private var hasBackgroundWork: Bool { queue.isRunning || library.current != nil }

    var body: some View {
        @Bindable var composer = composer
        VStack(spacing: 0) {
            header
            VStack(spacing: 8) {
                AttachmentChips()
                HStack(spacing: 8) {
                    TextField("Ask anything…", text: $composer.text)
                        .textFieldStyle(.plain).focused($focused).onSubmit { composer.send(to: agent) }
                    if agent.isBusy {
                        Button { agent.cancel() } label: { Image(systemName: "stop.circle.fill") }.buttonStyle(.borderless).help("Stop").accessibilityLabel("Stop")
                    }
                    Button { composer.sendToBackground() } label: { Image(systemName: "square.stack.3d.up") }
                        .buttonStyle(.borderless).disabled(!composer.canSend).keyboardShortcut(.return, modifiers: .command)
                        .help("Do this in the background (⌘↩)").accessibilityLabel("Do this in the background")
                    if !agent.isBusy || composer.canSend {
                        Button { composer.send(to: agent) } label: { Image(systemName: "arrow.up.circle.fill") }
                            .buttonStyle(.borderless).disabled(!composer.canSend).help(agent.isBusy ? String(localized: "Change what it is doing") : String(localized: "Send")).accessibilityLabel("Send")
                            .foregroundStyle(composer.canSend ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    }
                }
                .font(.title3)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                HStack {
                    if !mode.isEmpty { PolicyPill() }
                    Spacer()
                    if companion.runningCount > 0 {
                        Button { companion.stopEverything() } label: { Label("Stop Everything", systemImage: "stop.fill") }
                            .controlSize(.small).help("Stops the chat, every task and the routine that is running")
                    }
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 12)

            if mode.isEmpty {
                Divider()
                FreedomQuestion()
            }
            if !approvals.isEmpty || answer != nil || (agent.isBusy && stepCount > 0) {
                Divider()
                live
            }
            if !apps.isEmpty {
                Divider()
                appsRow
            }
            if !activeTasks.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(activeTasks) { task in
                        TaskRow(task: task).contentShape(Rectangle()).onTapGesture { show(.task(task.number)) }
                            .accessibilityAction(named: Text("Open")) { show(.task(task.number)) }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            if hasBackgroundWork {
                Divider()
                background
            }
            Divider()
            footer
        }
        .frame(width: 360)
        .overlay {
            if isTargeted {
                RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2)
                    .background(.regularMaterial.opacity(0.9), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay { Label("Drop to add to your message", systemImage: "paperclip").font(.headline).foregroundStyle(.tint) }
                    .padding(6).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            composer.attach(urls)
            return !urls.isEmpty
        } isTargeted: { isTargeted = $0 }
        .animation(.easeOut(duration: 0.15), value: isTargeted)
        .onAppear { focused = true }
    }

    // MARK: Sections

    private var header: some View {
        HStack(spacing: 10) {
            IconTile(symbol: "sparkle", size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text("Mac Assistant").font(.headline)
                HStack(spacing: 5) {
                    if companion.runningCount > 0 || hasBackgroundWork { ProgressView().controlSize(.mini) }
                    Text(status).font(.caption).foregroundStyle(approvals.isEmpty ? Color.secondary : Color.orange).lineLimit(1)
                }
            }
            Spacer()
            Button {
                speakReplies.toggle()
                try? AppModel.companion.config.set("voice.speakReplies", .bool(speakReplies))
                if !speakReplies { AppModel.companion.voice.silence() }
            } label: {
                Image(systemName: speakReplies ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(speakReplies ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: 30, height: 30)
                    .background(.quaternary.opacity(0.5), in: Circle())
            }
            .buttonStyle(.plain)
            .help(speakReplies ? String(localized: "Spoken replies are on. Click to mute.") : String(localized: "Spoken replies are off. Click to turn on."))
            .accessibilityLabel(speakReplies ? String(localized: "Turn off spoken replies") : String(localized: "Turn on spoken replies"))
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
        .onAppear { speakReplies = AppModel.companion.config.bool("voice.speakReplies") }
    }

    private var status: String {
        if !approvals.isEmpty { return String(localized: "Waiting for your approval") }
        if agent.isBusy { return stepCount > 0 ? String(localized: "Working") + " · " + (stepCount == 1 ? String(localized: "1 step") : String(localized: "\(stepCount) steps")) : String(localized: "Thinking…") }
        if !activeTasks.isEmpty { return activeTasks.count == 1 ? String(localized: "Working on 1 task") : String(localized: "Working on \(activeTasks.count) tasks") }
        if companion.routineRunner.isRunning { return String(localized: "Running a routine") }
        if AppModel.companion.voice.isListening { return String(localized: "Listening for “Hey Mac”") }
        if let chat = library.current { return String(localized: "Importing “\(chat.title)”…") }
        if let job = queue.current { return String(localized: "Transcribing “\(job.title)”…") }
        return greeting()
    }

    private var live: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(approvals) { entry in
                VStack(alignment: .leading, spacing: 8) {
                    Label("Needs your approval", systemImage: "hand.raised.fill").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    Text(friendlyStep(entry.text)).font(.callout.monospaced()).lineLimit(4)
                    HStack {
                        ForEach(entry.options.filter { $0.kind == "allow_once" || $0.kind == "reject_once" }) { option in
                            Button(option.kind == "allow_once" ? String(localized: "Allow") : String(localized: "Deny")) { AppModel.respond(toPermission: entry.id, allow: option.kind == "allow_once") }
                                .buttonStyle(.bordered).tint(option.kind == "reject_once" ? .red : nil).controlSize(.small)
                                .accessibilityLabel(option.kind == "allow_once" ? String(localized: "Allow") : String(localized: "Deny"))
                                .accessibilityHint(friendlyStep(entry.text))
                        }
                    }
                    StopAskingButton(entry: entry)
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if let answer {
                RichTextView(text: answer, font: .callout)
                Button("Continue in Mac Assistant") { show(.assistant) }.buttonStyle(.borderless).font(.caption).foregroundStyle(.tint)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var appsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Apps").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(apps.prefix(8)) { info in
                        Button { extensions.openWindow(extensionID: info.id) } label: {
                            VStack(spacing: 5) {
                                IconTile(symbol: info.manifest?.icon ?? "square.grid.2x2", size: 38)
                                Text(info.displayName).font(.caption).lineLimit(1).frame(width: 60)
                            }
                        }
                        .buttonStyle(.plain).help(info.manifest?.description ?? info.displayName)
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var background: some View {
        VStack(spacing: 0) {
            if let chat = library.current {
                Button { show(.conversation(chat.id)) } label: { ConversationRow(job: chat).padding(.horizontal, 16).padding(.vertical, 7).contentShape(Rectangle()) }.buttonStyle(.plain)
            }
            if let job = queue.current {
                Button { show(.job(job.id)) } label: { JobRow(job: job).padding(.horizontal, 16).padding(.vertical, 7).contentShape(Rectangle()) }.buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button("Open Mac Assistant") { show(.assistant) }
            Spacer()
            Button {
                let on = !AppModel.companion.voice.isListening
                try? AppModel.companion.config.set("voice.enabled", .bool(on))
                AppModel.companion.voice.syncWithConfig()
            } label: { Image(systemName: AppModel.companion.voice.isListening ? "mic.fill" : "mic.slash") }
                .help(AppModel.companion.voice.isListening ? String(localized: "Stop listening for the wake phrase") : String(localized: "Listen for the wake phrase"))
                .accessibilityLabel("Toggle listening")
            SettingsLink { Image(systemName: "gearshape") }
                .help("Settings").accessibilityLabel("Settings")
                .simultaneousGesture(TapGesture().onEnded { NSApp.activate(ignoringOtherApps: true) })
            Button { quit() } label: { Image(systemName: "power") }
                .help("Quit Mac Assistant").accessibilityLabel("Quit")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func quit() {
        let count = companion.runningCount
        if count > 0 {
            let alert = NSAlert()
            alert.messageText = String(localized: "Quit while I’m still working?")
            alert.informativeText = mode == ApprovalMode.unsupervised.rawValue
                ? String(localized: "The work stops now. Tasks go on by themselves the next time Mac Assistant opens, within a day.")
                : String(localized: "The work stops now. You can continue tasks later from the list.")
            alert.addButton(withTitle: String(localized: "Quit"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        NSApp.terminate(nil)
    }

    private func show(_ item: SidebarItem) {
        navigation.selection = item
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
