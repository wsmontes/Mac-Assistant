import AppKit
import AssistantCore

/// Reads the assistant's preferences and turns them into what `AgentSession` needs.
enum AgentSettings {
    static var defaults: UserDefaults { .standard }

    static func policy() -> ApprovalPolicy {
        let mode = ApprovalMode(rawValue: defaults.string(forKey: DefaultsKey.agentMode) ?? "") ?? .askEach
        let folder = defaults.string(forKey: DefaultsKey.agentFolder).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        return ApprovalPolicy(
            mode: mode,
            rules: GuidedRules(
                instructions: defaults.string(forKey: DefaultsKey.agentInstructions) ?? "",
                workFolder: folder,
                neverDelete: defaults.object(forKey: DefaultsKey.agentNeverDelete) as? Bool ?? true
            ),
            autoAllowReads: defaults.object(forKey: DefaultsKey.agentAutoReads) as? Bool ?? true
        )
    }

    /// Every way of changing the mode ends here, so it reaches the work already under way and answers what was waiting only
    /// because of the old mode.
    @MainActor
    static func setMode(_ mode: ApprovalMode) {
        guard mode != .unsupervised || policy().mode == .unsupervised else {
            // After the menu has closed, so the question does not open on top of it.
            DispatchQueue.main.async { if confirmUnsupervised() { store(mode) } }
            return
        }
        store(mode)
    }

    /// Asked once, every time the mode is turned on. What it allows cannot be undone by turning it off.
    @MainActor
    private static func confirmUnsupervised() -> Bool {
        let config = AppModel.companion.config
        let current = config.int("spend.dailyLimit")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Let Mac Assistant work without supervision?")
        alert.informativeText = String(localized: """
        It will delete, send, publish and spend without asking, also in routines, in tasks from other agents and while you’re away.

        The risk: a web page, email or file written to fool it could lead it to do something you did not want, with nobody watching.

        You can stop everything from the menu bar at any time. Only you can change this mode, the spending limit, the microphone and the agents it may call.
        """)
        let limits = [0, 5, 10, 20, 50, 100] + ([0, 5, 10, 20, 50, 100].contains(current) ? [] : [current])
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
        for limit in limits.sorted() {
            menu.addItem(withTitle: limit == 0 ? String(localized: "No daily spending limit") : String(localized: "Pause after US$ \(limit) a day"))
            menu.lastItem?.tag = limit
        }
        menu.selectItem(withTag: current)
        alert.accessoryView = menu
        alert.addButton(withTitle: String(localized: "Turn On"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        // Return must not turn this on by accident.
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        if let chosen = menu.selectedItem?.tag, chosen != current {
            Log.attempt(.storage, "Save the spending limit") { try config.set("spend.dailyLimit", .number(Double(chosen))) }
        }
        return true
    }

    @MainActor
    private static func store(_ mode: ApprovalMode) {
        defaults.set(mode.rawValue, forKey: DefaultsKey.agentMode)
        applyPolicy()
    }

    @MainActor
    static func applyPolicy() {
        let policy = policy()
        AppModel.agent.policy = policy
        AppModel.companion.routineRunner.session.policy = policy
        for task in AppModel.companion.tasks.tasks { task.session.policy = policy }
    }

    static var helperURL: URL? {
        Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("assistant-mcp")
    }

    static var ompURL: URL? {
        if let custom = defaults.string(forKey: DefaultsKey.ompPath), !custom.isEmpty,
           FileManager.default.isExecutableFile(atPath: custom) { return URL(fileURLWithPath: custom) }
        return AgentLaunchConfig.locateOMP()
    }

    /// The saved provider keys, under the names OMP reads.
    static var keyEnvironment: [String: String] {
        var environment: [String: String] = [:]
        for account in KeychainStore.Account.allCases {
            if let name = account.environmentName, let key = KeychainStore.read(account) { environment[name] = key }
        }
        return environment
    }

    /// False on a Mac where nobody has given a key or logged in to OMP. Without one OMP silently picks any local model it
    /// finds and fails with an error about that model, so the app asks for a key first.
    static var hasAccount: Bool {
        let omp = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".omp/agent")
        return !keyEnvironment.isEmpty
            || KeychainStore.Account.allCases.contains { $0.environmentName.map { ProcessInfo.processInfo.environment[$0] != nil } ?? false }
            || ["config.yml", "models.yml"].contains { FileManager.default.fileExists(atPath: omp.appendingPathComponent($0).path) }
    }

    /// Where the assistant works when no folder was chosen.
    static var fallbackFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Agent", isDirectory: true)
    }

    @MainActor
    static func launchConfig() -> AgentLaunchConfig {
        let policy = policy()
        let fm = FileManager.default
        let fallback = fallbackFolder
        let directory = policy.rules.workFolder.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil } ?? fallback
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var helperEnvironment = TranscriptionSettings.fromDefaults().environment
        if let models = ModelStore.bundledRoot, fm.fileExists(atPath: models.path) {
            helperEnvironment["ASSISTANT_BUNDLED_MODELS"] = models.path
        }
        if let resources = Bundle.main.resourceURL?.path {
            helperEnvironment["ASSISTANT_RESOURCES"] = resources
        }
        let model = defaults.string(forKey: DefaultsKey.agentModel)
        let perceptionConfig = ConfigStore()
        let browser = perceptionConfig.string("perception.defaultBrowserApp").trimmingCharacters(in: .whitespacesAndNewlines)
        var config = AgentLaunchConfig(
            ompURL: ompURL, helperURL: helperURL, workingDirectory: directory,
            environment: keyEnvironment, helperEnvironment: helperEnvironment,
            preferredModel: (model?.isEmpty ?? true) ? nil : model,
            memoryDigest: Mind.shared.knowledge?.briefing() ?? MemoryStore().digest(),
            perception: AgentPerceptionConfig(enabled: perceptionConfig.bool("perception.enabled"),
                                               defaultBrowserApp: browser.isEmpty ? "Google Chrome" : browser),
            settingsOverlay: Bundle.main.url(forResource: "omp-overrides", withExtension: "yml")
        )
        config.about = Mind.shared.brief()
        return config
    }
}
