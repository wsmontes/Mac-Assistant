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
    case memory
    case routines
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
        queue.onJobFinished = { Notifier.jobFinished(title: $0.title, state: $0.state, id: $0.id) }
        return queue
    }()

    static let library: ConversationLibrary = {
        _ = migrated
        let library = ConversationLibrary(settingsProvider: TranscriptionSettings.fromDefaults)
        library.onJobFinished = { Notifier.jobFinished(title: $0.title, state: $0.state, id: $0.id) }
        return library
    }()

    static let navigation = Navigation()
    static let composer = Composer()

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
                Notifier.post(id: UUID(), heading: "Could not open the window", body: problem)
            }
        case "show":
            navigation.windowRequest += 1
        default:
            break
        }
    }

    static let agent: AgentSession = {
        _ = migrated
        let session = AgentSession(policy: AgentSettings.policy(), configProvider: AgentSettings.launchConfig)
        session.onNeedsAttention = {
            navigation.selection = .assistant
            navigation.windowRequest += 1
            Notifier.post(id: UUID(), heading: "Assistant needs approval", body: "Open Mac Assistant to review the action.")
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

enum Notifier {
    /// Notifications need a real app bundle, so they are skipped under `swift run`.
    private static var available: Bool { Bundle.main.bundleIdentifier != nil }

    static func requestAuthorization() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    @MainActor
    static func jobFinished(title: String, state: TranscriptionJob.State, id: UUID) {
        switch state {
        case .finished: post(id: id, heading: "Transcription ready", body: title)
        case .failed(let message): post(id: id, heading: "Transcription failed", body: "\(title): \(message)")
        default: break
        }
    }

    @MainActor
    static func jobFinished(title: String, state: ConversationJob.State, id: UUID) {
        switch state {
        case .ready: post(id: id, heading: "Conversation ready", body: title)
        case .failed(let message): post(id: id, heading: "Import failed", body: "\(title): \(message)")
        default: break
        }
    }

    static func post(id: UUID, heading: String, body: String) {
        guard available, UserDefaults.standard.object(forKey: DefaultsKey.notify) as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = heading
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil))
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
        panel.message = "Choose audio, video, a WhatsApp export (.zip) or a folder"
        panel.prompt = "Add"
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
