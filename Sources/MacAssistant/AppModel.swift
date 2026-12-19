import AppKit
import SwiftUI
import UserNotifications
import AssistantCore

enum DefaultsKey {
    static let engine = "engine"
    static let model = "model"
    static let language = "language"
    static let showInDock = "showInDock"
    static let notify = "notifyWhenFinished"
    static let quickPanel = "quickPanelEnabled"
    static let quickShortcut = "quickPanelShortcut"
    static let agentMode = "agentMode"
    static let agentInstructions = "agentInstructions"
    static let agentFolder = "agentWorkFolder"
    static let agentNeverDelete = "agentNeverDelete"
    static let agentAutoReads = "agentAutoReads"
    static let agentModel = "agentModel"
    static let ompPath = "ompPath"
    static let apiBaseURL = "apiBaseURL"
    static let apiModel = "apiModel"
    static let apiUseOpenAIKey = "apiUseOpenAIKey"
}

extension TranscriptionSettings {
    static func fromDefaults() -> TranscriptionSettings {
        let d = UserDefaults.standard
        var engine = EngineID(rawValue: d.string(forKey: DefaultsKey.engine) ?? "") ?? .apple
        if !engine.isAvailable { engine = .whisper }
        return TranscriptionSettings(
            engine: engine,
            model: WhisperModel(rawValue: d.string(forKey: DefaultsKey.model) ?? "") ?? .base,
            language: d.string(forKey: DefaultsKey.language) ?? TranscriptionLanguage.auto,
            api: apiConfig()
        )
    }

    /// The Cloud API setup, or nil until an address, model and key are all present.
    static func apiConfig() -> APIConfig? {
        let d = UserDefaults.standard
        let useOpenAI = d.object(forKey: DefaultsKey.apiUseOpenAIKey) as? Bool ?? true
        guard let key = KeychainStore.read(useOpenAI ? .openai : .transcription),
              let base = URL(string: d.string(forKey: DefaultsKey.apiBaseURL) ?? APIConfig.defaultBaseURL.absoluteString) else { return nil }
        return APIConfig(baseURL: base, model: d.string(forKey: DefaultsKey.apiModel) ?? APIConfig.knownModels[0], apiKey: key)
    }
}

enum SidebarItem: Hashable {
    case assistant
    case materials
    case material(String)
    case apps
    case monitors
    case memory
    case routines
    case activity
    case history
    case task(Int)
    case installed(String)
    case job(UUID)
    case conversation(UUID)
}

@MainActor @Observable
final class Navigation {
    var selection: SidebarItem? = .assistant
    /// Bumped to ask the always-alive menu bar label to open the main window.
    var windowRequest = 0
}

/// App-wide state shared by the menu bar popover, the main window and the app delegate.
@MainActor
enum AppModel {
    /// Runs the one-time migration before anything reads preferences.
    private static let migrated: Bool = { Migration.run(); return true }()

    static let queue: JobQueue = {
        _ = migrated
        let queue = JobQueue(settingsProvider: TranscriptionSettings.fromDefaults)
        queue.restore(history.store?.transcripts() ?? [])
        queue.onJobRemoved = { history.deleteTranscript($0.id) }
        queue.onJobFinished = {
            if let transcript = $0.saved { history.save(transcript) }
            Notifier.jobFinished(title: $0.title, state: $0.state, id: $0.id, segments: $0.segments, seconds: $0.elapsed, engine: $0.engineName)
        }
        return queue
    }()

    static let library: ConversationLibrary = {
        _ = migrated
        let library = ConversationLibrary(settingsProvider: TranscriptionSettings.fromDefaults)
        library.onJobFinished = {
            Notifier.jobFinished(title: $0.title, state: $0.state, id: $0.id, messages: $0.chat?.messages.count ?? 0,
                                 voiceNotes: $0.transcripts.count, failures: $0.failures.count)
        }
        return library
    }()

    static let history: HistoryKeeper = { _ = migrated; return HistoryKeeper() }()
    static let usage = UsageLog()
    static let navigation = Navigation()
    static let composer = Composer()
    static let activity = ActivityLog()
    /// When the current chat turn began, so a long one can be announced when it ends and you are elsewhere.
    static var lastSend = Date()

    static func show(_ item: SidebarItem) {
        navigation.selection = item
        navigation.windowRequest += 1
    }

    /// Shows a conversation from the history in the chat, ready to go on.
    static func openConversation(_ id: UUID) {
        if id != agent.conversationID {
            guard !agent.isBusy, let saved = history.store?.conversation(id) else { show(.history); return }
            agent.restore(saved)
        }
        show(.assistant)
    }

    /// Opens what a notification points at: "assistant", "routines", "job:<id>", "conversation:<id>" or "history:<id>".
    static func open(item: String) {
        let parts = item.split(separator: ":", maxSplits: 1).map(String.init)
        switch parts.first {
        case "job": if parts.count == 2, let id = UUID(uuidString: parts[1]) { show(.job(id)) }
        case "conversation": if parts.count == 2, let id = UUID(uuidString: parts[1]) { show(.conversation(id)) }
        case "history": if parts.count == 2, let id = UUID(uuidString: parts[1]) { openConversation(id) }
        case "routines": show(.routines)
        case "monitors": show(.monitors)
        case "material": if parts.count == 2 { show(.material(parts[1])) }
        case "task": if parts.count == 2, let number = Int(parts[1]) { show(.task(number)) }
        default: show(.assistant)
        }
    }

    static let extensions: ExtensionHost = {
        _ = migrated
        let host = ExtensionHost()
        host.start()
        return host
    }()

    static let companion: Companion = {
        let companion = Companion(agent: agent)
        return companion
    }()

    /// Handles `macassistant://` links, which is how the tool server and other apps ask this app to do things.
    static func handle(_ url: URL) {
        guard url.scheme == "macassistant" else { return }
        if companion.handle(url) { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        switch url.host {
        case "open-window":
            guard let id = value("extension") else { return }
            if let problem = extensions.openWindow(extensionID: id, windowID: value("window")) {
                Notifier.post(id: UUID(), heading: String(localized: "Could not open the window"), body: problem)
            }
        case "show":
            navigation.windowRequest += 1
        case "ask":
            // Lets Shortcuts, scripts and other apps put a question to the assistant: macassistant://ask?q=...&send=1
            // Any web page can open such a link, so it only fills in the question. Sending it is the user's, unless they chose otherwise.
            guard let question = value("q")?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty else { QuickPanelController.shared.show(); return }
            let send = value("send") == "1" && companion.config.bool("links.autoSend") && composer.text.isEmpty && composer.attachments.isEmpty
            composer.text = composer.text.isEmpty ? question : composer.text + "\n" + question
            QuickPanelController.shared.show()
            if send { composer.send(to: agent) }
        case "quick":
            QuickPanelController.shared.toggle()
        case "diagnose":
            // Writes what the system currently allows to Diagnostics.json, for support and tests.
            Task {
                var report = await SetupAssistant.shared.report().object ?? [:]
                report["followMode"] = .string(companion.config.string("follow.mode"))
                report["narrate"] = .bool(companion.config.bool("notifications.narrate"))
                let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Diagnostics.json")
                try? JSONValue.object(report).serialized(pretty: true).write(to: file, atomically: true, encoding: .utf8)
            }
        case "live-view":
            guard let app = value("app"), !app.isEmpty else { return }
            LiveViewController.shared.request(app: app, title: value("title"), caption: value("caption") ?? "",
                                              taskID: value("task"), objective: value("objective"))
        case "live-view-caption":
            LiveViewController.shared.setCaption(value("text") ?? "")
        case "live-view-hide":
            LiveViewController.shared.hide()
        default:
            break
        }
    }

    /// Developer aid: ASSISTANT_PREVIEW_TRAIL=<folder of .jsonl captures> shows them as conversation turns, without the agent.
    private static func previewTrail(in folder: String, on session: AgentSession) {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
        let goals = [
            "Faça um plano curto e depois descubra onde o chat é desenhado em Sources/MacAssistant e quantos arquivos Swift há em Sources/AssistantCore. Só leitura.",
            "Use dois subagentes em paralelo para listar os arquivos Swift de Agent e de Companion e me diga os dois totais.",
        ]
        let turns = files.enumerated().map { index, name -> (goal: String, updates: [JSONValue]) in
            let text = (try? String(contentsOfFile: folder + "/" + name, encoding: .utf8)) ?? ""
            let updates = text.split(separator: "\n").compactMap { line -> JSONValue? in
                guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
                      message["method"]?.string == "session/update" else { return nil }
                return message["params"]?["update"]
            }
            return (goals[min(index, goals.count - 1)], updates)
        }
        session.replayForPreview(turns, leaveLastRunning: ProcessInfo.processInfo.environment["ASSISTANT_PREVIEW_RUNNING"] != nil)
    }

    /// Answers an approval wherever it is waiting: the main conversation or one of the spoken tasks.
    @discardableResult
    static func respond(toPermission id: UUID, allow: Bool) -> Bool {
        if agent.respond(toPermission: id, allow: allow) { return true }
        return companion.tasks.tasks.contains { $0.session.respond(toPermission: id, allow: allow) }
    }

    static let agent: AgentSession = {
        _ = migrated
        let session = AgentSession(policy: AgentSettings.policy(), configProvider: AgentSettings.launchConfig)
        session.onPerceptionSignal = { signal in PerceptionService.shared.handle(signal) }
        session.onNeedsAttention = { entry in
            // Tell the user where they are. Do not pull a window in front of whatever they are typing.
            navigation.selection = .assistant
            Notifier.approvalNeeded(entry)
            // If the system will not show a notification, put the question where it cannot be missed.
            Task { if await Notifier.authorization() != .authorized { QuickPanelController.shared.show(focus: false) } }
        }
        session.onPermissionResolved = { entry in Notifier.remove([entry.id.uuidString]) }
        session.onSave = { history.save($0) }
        session.onSpend = { usage.addSpend($0) }
        if let folder = ProcessInfo.processInfo.environment["ASSISTANT_PREVIEW_TRAIL"] { previewTrail(in: folder, on: session) }
        session.onActivity = { event in
            activity.append(event)
            guard event.kind == .finished else { return }
            LiveViewController.shared.turnFinished()
            if event.source == "chat" { Notifier.turnFinished(answer: event.text, took: Date().timeIntervalSince(lastSend)) }
        }
        return session
    }()

    /// Accepts anything the user drops or chooses: media files, WhatsApp exports (folder or .zip)
    /// and folders holding any mix of those, at any depth.
    static func ingest(_ urls: [URL]) {
        Task {
            let result = await Task.detached { FolderScanner.scan(urls) }.value
            var firstSelection: SidebarItem?
            for chat in result.chats {
                let job = library.add(chat)
                firstSelection = firstSelection ?? .conversation(job.id)
            }
            if let job = queue.add(result.media).last {
                firstSelection = firstSelection ?? .job(job.id)
            }
            if let firstSelection {
                navigation.selection = firstSelection
                navigation.windowRequest += 1
            }
        }
    }
}

enum FilePicker {
    /// Files, folders and WhatsApp exports (.zip) in one panel.
    @MainActor
    static func choose() -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie, .zip, .folder]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.message = String(localized: "Choose audio, video, a WhatsApp export (.zip) or a folder")
        panel.prompt = String(localized: "Add")
        return panel.runModal() == .OK ? panel.urls : []
    }
}

extension Segment {
    var startLabel: String {
        let total = Int(start)
        let h = total / 3600, m = (total / 60) % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
