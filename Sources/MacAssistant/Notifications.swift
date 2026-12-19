import AppKit
import AssistantCore
import UserNotifications

/// System notifications that carry their own controls, grouped by task, and worded by the model.
///
/// Two rules shape this file. The words may come from a model, but the risk label and the raw action never do, so a
/// crafted command cannot make itself sound harmless. And an approval for a high-risk action offers no Allow button
/// in the banner: it can only be approved inside the app, where the whole action is on screen.
@MainActor
enum Notifier {
    static let delegate = NotificationDelegate()
    private static var available: Bool { Bundle.main.bundleIdentifier != nil }
    private static var center: UNUserNotificationCenter { .current() }

    enum Category {
        static let approval = "approval"
        static let approvalRisky = "approval.risky"
        static let result = "result"
        static let liveView = "liveview"
    }

    static func start() {
        guard available else { return }
        center.delegate = delegate
        let allow = UNNotificationAction(identifier: "allow", title: String(localized: "Allow"), options: [])
        let deny = UNNotificationAction(identifier: "deny", title: String(localized: "Deny"), options: [.destructive])
        let review = UNNotificationAction(identifier: "open", title: String(localized: "Review…"), options: [.foreground])
        let open = UNNotificationAction(identifier: "open", title: String(localized: "Open"), options: [.foreground])
        let watch = UNNotificationAction(identifier: "watch", title: String(localized: "Watch"), options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Category.approval, actions: [allow, deny, review], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: Category.approvalRisky, actions: [deny, review], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: Category.result, actions: [open], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: Category.liveView, actions: [watch], intentIdentifiers: [], options: []),
        ])
    }

    /// Shows the system's own permission prompt. Called from the setup assistant, in context.
    static func requestAuthorization() async {
        guard available else { return }
        NSApp.activate(ignoringOtherApps: true)
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    /// What the system lets this app do with notifications right now.
    static func authorization() async -> UNAuthorizationStatus {
        guard available else { return .notDetermined }
        return await center.notificationSettings().authorizationStatus
    }

    static func authorizationName(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized: String(localized: "allowed")
        case .denied: String(localized: "denied")
        case .notDetermined: String(localized: "not asked yet")
        case .provisional: String(localized: "provisional")
        case .ephemeral: "ephemeral"
        @unknown default: "unknown"
        }
    }

    static var settingsURL: URL { URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")! }

    static var narrationEnabled: Bool { AppModel.companion.config.bool("notifications.narrate") }

    /// A model call that writes the words, or nil when narration is off or OMP is missing.
    static func narrator() -> Narrator {
        guard narrationEnabled, let omp = AgentSettings.ompURL else { return Narrator(model: nil) }
        let model = UserDefaults.standard.string(forKey: DefaultsKey.agentModel)
        return Narrator(model: OMPOneShot(executable: omp, model: (model?.isEmpty ?? true) ? nil : model, environment: AgentSettings.keyEnvironment))
    }

    // MARK: Posting

    /// Shim for simple notices.
    static func post(id: UUID, heading: String, body: String, open item: String? = nil) {
        send(id: id.uuidString, title: heading, subtitle: nil, body: body, category: item == nil ? nil : Category.result, thread: "general",
             info: item.map { ["kind": "open", "item": $0] } ?? [:])
    }

    private static func send(id: String, title: String, subtitle: String?, body: String, category: String?, thread: String,
                             info: [String: String], sound: Bool = true) {
        guard available, UserDefaults.standard.object(forKey: DefaultsKey.notify) as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        if let subtitle { content.subtitle = subtitle }
        content.body = body
        content.threadIdentifier = thread
        content.interruptionLevel = .active
        if sound { content.sound = .default }
        if let category { content.categoryIdentifier = category }
        content.userInfo = info
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    static func remove(_ ids: [String]) {
        guard available else { return }
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    // MARK: Approvals

    @MainActor
    static func approvalNeeded(_ entry: AgentEntry) {
        guard let call = entry.call else { return }
        let risk = ApprovalPolicy.risk(of: call)
        let action = friendlyStep(entry.text)
        let risky = risk == .high
        // What the notification says first is plain and fixed. The model only rewrites the body below it.
        let fallback = String(localized: "Mac Assistant wants to: \(String(action.prefix(110)))")
        let id = entry.id.uuidString
        send(id: id, title: risky ? String(localized: "Risky action: your approval is needed") : String(localized: "Approval needed"),
             subtitle: String(action.prefix(80)), body: fallback,
             category: risky ? Category.approvalRisky : Category.approval, thread: "approvals",
             info: ["kind": "approval", "entry": id, "risk": risk.rawValue])

        let narrator = narrator()
        guard narrator.model != nil else { return }
        let facts: JSONValue = ["action": .string(String(action.prefix(400))), "kind": .string(call.kind),
                                "input": .string(String((call.rawInput?.serialized() ?? "").prefix(500)))]
        Task {
            let text = await narrator.approval(facts: facts, fallback: fallback)
            guard text != fallback, entry.resolution == .pending else { return }   // still waiting, and the model said something
            send(id: id, title: risky ? String(localized: "Risky action: your approval is needed") : String(localized: "Approval needed"),
                 subtitle: String(action.prefix(80)), body: text,
                 category: risky ? Category.approvalRisky : Category.approval, thread: "approvals",
                 info: ["kind": "approval", "entry": id, "risk": risk.rawValue], sound: false)
        }
    }

    // MARK: Results

    @MainActor
    static func jobFinished(title: String, state: TranscriptionJob.State, id: UUID, segments: [Segment] = [], seconds: Double? = nil, engine: String = "") {
        switch state {
        case .finished:
            let words = segments.reduce(0) { $0 + $1.text.split(separator: " ").count }
            result(id: id, heading: String(localized: "Transcription ready"), fallback: title, open: "job:\(id.uuidString)", facts: [
                "task": "transcription", "file": .string(title), "words": .number(Double(words)),
                "seconds": .number(seconds ?? 0), "engine": .string(engine),
            ])
        case .failed(let message):
            result(id: id, heading: String(localized: "Transcription failed"), fallback: "\(title): \(message)", open: "job:\(id.uuidString)", facts: [
                "task": "transcription", "file": .string(title), "error": .string(message),
            ])
        default: break
        }
    }

    @MainActor
    static func jobFinished(title: String, state: ConversationJob.State, id: UUID, messages: Int = 0, voiceNotes: Int = 0, failures: Int = 0) {
        switch state {
        case .ready:
            result(id: id, heading: String(localized: "Conversation ready"), fallback: title, open: "conversation:\(id.uuidString)", facts: [
                "task": "whatsapp import", "chat": .string(title), "messages": .number(Double(messages)),
                "voiceNotesTranscribed": .number(Double(voiceNotes)), "failedTranscriptions": .number(Double(failures)),
            ])
        case .failed(let message):
            result(id: id, heading: String(localized: "Import failed"), fallback: "\(title): \(message)", open: "conversation:\(id.uuidString)", facts: [
                "task": "whatsapp import", "chat": .string(title), "error": .string(message),
            ])
        default: break
        }
    }

    /// Posts at once with `fallback`, then swaps in the model's wording when it arrives.
    @MainActor
    private static func result(id: UUID, heading: String, fallback: String, open: String, facts: JSONValue) {
        let info = ["kind": "open", "item": open]
        send(id: id.uuidString, title: heading, subtitle: nil, body: fallback, category: Category.result, thread: "results", info: info)
        let narrator = narrator()
        guard narrator.model != nil else { return }
        Task {
            let text = await narrator.result(facts: facts, fallback: fallback)
            if text != fallback { send(id: id.uuidString, title: heading, subtitle: nil, body: text, category: Category.result, thread: "results", info: info, sound: false) }
        }
    }

    /// When a long chat turn ends while you are elsewhere, say so with the assistant's own closing words.
    @MainActor
    static func turnFinished(answer: String, took seconds: TimeInterval) {
        guard seconds > 8, !NSApp.isActive else { return }
        let sentence = answer.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? answer
        guard !sentence.isEmpty else { return }
        send(id: UUID().uuidString, title: String(localized: "Finished"), subtitle: nil, body: String(sentence.prefix(140)), category: Category.result,
             thread: "results", info: ["kind": "open", "item": "assistant"])
    }

    @MainActor
    static func liveViewAvailable(app: String, caption: String) {
        send(id: "liveview", title: String(localized: "Working in \(app)"), subtitle: nil, body: caption.isEmpty ? String(localized: "Watch what it is doing.") : caption,
             category: Category.liveView, thread: "liveview", info: ["kind": "watch"], sound: false)
    }
}

@MainActor
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let info = notification.request.content.userInfo
        let kind = info["kind"] as? String
        return await MainActor.run {
            // Do not repeat what is already in front of you.
            if NSApp.isActive, AppModel.navigation.selection == .assistant, kind == "approval" || kind == "open" { return [] }
            return [.banner, .list, .sound]
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        await MainActor.run {
            switch info["kind"] as? String {
            case "approval":
                guard let raw = info["entry"] as? String, let id = UUID(uuidString: raw) else { return }
                switch action {
                case "allow" where (info["risk"] as? String) != "high": AppModel.respond(toPermission: id, allow: true)
                case "deny": AppModel.respond(toPermission: id, allow: false)
                default: AppModel.show(.assistant)
                }
            case "watch":
                LiveViewController.shared.showNow()
            case "open":
                AppModel.open(item: info["item"] as? String ?? "assistant")
            default:
                AppModel.show(.assistant)
            }
        }
    }
}
