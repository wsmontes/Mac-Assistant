import AppKit
import ApplicationServices
import AssistantCore
import Observation

/// Takes a new Mac from "app copied" to "everything works": checks the key, proves the model answers, and then lets the
/// assistant itself look for what is missing and fix it.
@MainActor @Observable
final class SetupAssistant {
    static let shared = SetupAssistant()

    enum Connection: Equatable { case unknown, checking, ready, failed(String) }

    private(set) var connection: Connection = .unknown
    private(set) var developerTools = true
    private(set) var repairTask: Int?

    var repairing: Bool { repairTask.flatMap { AppModel.companion.tasks.task($0) }.map { $0.isRunning || $0.isQueued } ?? false }
    var repairSummary: String? {
        guard let repairTask, let task = AppModel.companion.tasks.task(repairTask), !task.isRunning, !task.isQueued else { return nil }
        return task.result.isEmpty ? task.line : task.result
    }

    /// The step the repair wants to do and cannot without the user.
    var pendingApproval: AgentEntry? { repairTask.flatMap { AppModel.companion.tasks.task($0) }?.session.pendingApprovals.first }

    /// Saves the key only if DeepSeek accepts it, then finishes the setup on its own.
    func connect(deepSeekKey key: String) async {
        connection = .checking
        switch await DeepSeekAccount.check(key: key) {
        case .refused: connection = .failed(String(localized: "DeepSeek did not accept this key. Copy it again from platform.deepseek.com.")); return
        case .noCredit: connection = .failed(String(localized: "The key is right, but the DeepSeek account has no credit. Add some at platform.deepseek.com and try again.")); return
        case .unreachable(let why): connection = .failed(String(localized: "Could not reach DeepSeek. \(why)")); return
        case .ready: break
        }
        guard KeychainStore.save(key, for: .deepseek) else { connection = .failed(String(localized: "macOS did not let me save the key in the Keychain.")); return }
        if (UserDefaults.standard.string(forKey: DefaultsKey.agentModel) ?? "").isEmpty {
            UserDefaults.standard.set(DeepSeekAccount.defaultModel, forKey: DefaultsKey.agentModel)
        }
        let config = AppModel.companion.config
        if config.string("voice.conductorModel").isEmpty { try? config.set("voice.conductorModel", .string(DeepSeekAccount.defaultModel)) }
        await testEngine()
        if connection == .ready { await repair() }
    }

    /// One real question to the model, through the same engine the assistant uses.
    func testEngine() async {
        guard let omp = AgentSettings.ompURL else { connection = .failed(String(localized: "The assistant’s engine is missing. Install Mac Assistant again.")); return }
        guard AgentSettings.hasAccount else { connection = .unknown; return }
        connection = .checking
        let model = UserDefaults.standard.string(forKey: DefaultsKey.agentModel)
        let oneShot = OMPOneShot(executable: omp, model: (model?.isEmpty ?? true) ? nil : model, environment: AgentSettings.keyEnvironment)
        // The first run unpacks the engine, which takes longer than any later one.
        let answer = try? await oneShot.complete("Reply with the single word: ready", timeout: 90)
        connection = answer?.isEmpty == false ? .ready : .failed(String(localized: "The model did not answer. Check the internet connection and try again."))
    }

    func refreshTools() async { developerTools = await Task.detached { DeveloperTools.isInstalled }.value }

    /// Hands the state of this Mac to the assistant as a normal task, with the approvals the user chose.
    func repair() async {
        guard !repairing else { return }
        let report = await report().serialized(pretty: true)
        let result = AppModel.companion.tasks.execute("task_start", [
            "title": "Check and finish the setup", "origin": "setup", "instructions": .string(SetupRepair.instructions(report: report)),
        ])
        repairTask = result["number"]?.int
        if let error = result["error"]?.string { connection = .failed(error) }
    }

    /// The state of everything the assistant depends on. No keys, only whether one is there.
    func report() async -> JSONValue {
        let permissions = Permissions()
        await permissions.refresh()
        await refreshTools()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let free = (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        func name(_ state: Permissions.State) -> JSONValue { .string(state == .allowed ? "allowed" : state == .denied ? "denied" : "not asked yet") }
        return [
            "bundle": .string(Bundle.main.bundleIdentifier ?? ""),
            "app": .string(Bundle.main.bundlePath),
            "version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""),
            "macOS": .string(ProcessInfo.processInfo.operatingSystemVersionString),
            "omp": .string(AgentSettings.ompURL?.path ?? ""),
            "account": .bool(AgentSettings.hasAccount),
            "model": .string(UserDefaults.standard.string(forKey: DefaultsKey.agentModel) ?? ""),
            "developerTools": .bool(developerTools),
            "chrome": .bool(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") != nil),
            "browserExtension": .bool(FileManager.default.fileExists(atPath: home.appendingPathComponent(".omp/browser-relay/installs.json").path)),
            "freeDiskGB": .number(Double(free / 1_000_000_000)),
            "notifications": .string(Notifier.authorizationName(await Notifier.authorization())),
            "screenRecording": .bool(CGPreflightScreenCaptureAccess()),
            "permissions": .object(["notifications": name(permissions.notifications), "accessibility": name(permissions.accessibility),
                                    "screenRecording": name(permissions.screen), "microphone": name(permissions.microphone),
                                    "speech": name(permissions.speech), "folders": name(permissions.folders)]),
        ]
    }
}
