import Foundation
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

    static func launchConfig() -> AgentLaunchConfig {
        let policy = policy()
        let fm = FileManager.default
        let fallback = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Agent", isDirectory: true)
        let directory = policy.rules.workFolder.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil } ?? fallback
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var helperEnvironment = TranscriptionSettings.fromDefaults().environment
        if let models = ModelStore.bundledRoot, fm.fileExists(atPath: models.path) {
            helperEnvironment["ASSISTANT_BUNDLED_MODELS"] = models.path
        }
        let model = defaults.string(forKey: DefaultsKey.agentModel)
        let perceptionConfig = ConfigStore()
        let browser = perceptionConfig.string("perception.defaultBrowserApp").trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentLaunchConfig(
            ompURL: ompURL, helperURL: helperURL, workingDirectory: directory,
            environment: keyEnvironment, helperEnvironment: helperEnvironment,
            preferredModel: (model?.isEmpty ?? true) ? nil : model,
            memoryDigest: MemoryStore().digest(),
            perception: AgentPerceptionConfig(enabled: perceptionConfig.bool("perception.enabled"),
                                               defaultBrowserApp: browser.isEmpty ? "Google Chrome" : browser),
            settingsOverlay: Bundle.main.url(forResource: "omp-overrides", withExtension: "yml")
        )
    }
}
