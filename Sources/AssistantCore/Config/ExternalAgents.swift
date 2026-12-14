import Foundation

/// How to run another agent (Codex, Claude Code, OMP or anything with a command line) for one task.
public struct AgentProfile: Equatable, Sendable {
    public var id: String
    public var name: String
    public var executable: String
    /// Arguments for a one-shot, non-interactive run. `{prompt}` is replaced by the task.
    public var arguments: [String]
    /// Files that describe how this agent is set up, so the assistant can read and understand them.
    public var configFiles: [String]
    public var enabled: Bool
    public var timeoutSeconds: Int

    public static let builtIn: [AgentProfile] = [
        AgentProfile(id: "codex", name: "Codex (OpenAI)", executable: "codex", arguments: ["exec", "--skip-git-repo-check", "{prompt}"],
                     configFiles: ["~/.codex/config.toml", "~/.codex/AGENTS.md", "AGENTS.md"], enabled: true, timeoutSeconds: 600),
        AgentProfile(id: "claude", name: "Claude Code (Anthropic)", executable: "claude", arguments: ["-p", "{prompt}"],
                     configFiles: ["~/.claude/CLAUDE.md", "~/.claude/settings.json", "CLAUDE.md", ".claude/settings.json"], enabled: true, timeoutSeconds: 600),
        AgentProfile(id: "omp", name: "OMP", executable: "omp", arguments: ["-p", "{prompt}"],
                     configFiles: ["AGENTS.md"], enabled: true, timeoutSeconds: 600),
    ]

    static func decode(id: String, from value: JSONValue) throws -> AgentProfile {
        guard id.range(of: "^[a-z0-9][a-z0-9-]*$", options: .regularExpression) != nil else {
            throw ConfigError.invalid("Agent id must be lowercase letters, digits and hyphens.")
        }
        guard let object = value.object else { throw ConfigError.invalid("An agent profile is an object.") }
        guard let executable = object["executable"]?.string, !executable.isEmpty else { throw ConfigError.invalid("agents.\(id).executable is required.") }
        let arguments = object["arguments"]?.array?.compactMap(\.string) ?? ["{prompt}"]
        guard arguments.contains(where: { $0.contains("{prompt}") }) else { throw ConfigError.invalid("agents.\(id).arguments must contain {prompt}.") }
        return AgentProfile(id: id, name: object["name"]?.string ?? id, executable: executable, arguments: arguments,
                            configFiles: object["configFiles"]?.array?.compactMap(\.string) ?? [],
                            enabled: object["enabled"]?.bool ?? true, timeoutSeconds: min(max(object["timeoutSeconds"]?.int ?? 600, 5), 3600))
    }
}

public enum ExternalAgents {
    /// Built-in profiles overlaid with `agents.*` from the config. A custom entry with the same id replaces the built-in one.
    public static func profiles(config: ConfigStore) -> [AgentProfile] {
        var byID = Dictionary(uniqueKeysWithValues: AgentProfile.builtIn.map { ($0.id, $0) })
        for (id, value) in config.document()["agents"]?.object ?? [:] {
            if let profile = try? AgentProfile.decode(id: id, from: value) { byID[id] = profile }
        }
        return byID.values.sorted { $0.id < $1.id }
    }

    public static func locate(_ executable: String) -> URL? {
        if executable.contains("/") {
            let path = (executable as NSString).expandingTildeInPath
            return FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.bun/bin", "/usr/bin"]
            + (ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? [])
        return folders.map { URL(fileURLWithPath: $0).appendingPathComponent(executable) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Runs one task and returns what the agent printed. The prompt is passed as a single argument, never through a shell.
    public static func ask(_ profile: AgentProfile, prompt: String, directory: URL?) async throws -> String {
        guard profile.enabled else { throw ConfigError.invalid("\(profile.id) is disabled.") }
        guard let executable = locate(profile.executable) else { throw ConfigError.invalid("\(profile.executable) is not installed.") }
        let process = Process()
        process.executableURL = executable
        process.arguments = profile.arguments.map { $0.replacingOccurrences(of: "{prompt}", with: prompt) }
        process.currentDirectoryURL = directory ?? FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = (["\(NSHomeDirectory())/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] + (environment["PATH"]?.split(separator: ":").map(String.init) ?? [])).joined(separator: ":")
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let collector = OutputCollector()
        out.fileHandleForReading.readabilityHandler = { handle in collector.append(handle.availableData) }
        try process.run()
        let deadline = Date().addingTimeInterval(Double(profile.timeoutSeconds))
        while process.isRunning {
            if Date() > deadline {
                process.terminate()
                out.fileHandleForReading.readabilityHandler = nil
                throw ConfigError.invalid("\(profile.id) did not finish within \(profile.timeoutSeconds) s.")
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        out.fileHandleForReading.readabilityHandler = nil
        collector.append(out.fileHandleForReading.readDataToEndOfFile())
        let text = collector.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw ConfigError.invalid("\(profile.id) exited with status \(process.terminationStatus). \(String(text.suffix(500)))")
        }
        return text
    }

    /// The agent's own setup files that exist, with their contents (capped), so the assistant can learn its rules.
    public static func inspect(_ profile: AgentProfile, directory: URL?, limit: Int = 6000) -> [String: String] {
        var found: [String: String] = [:]
        for entry in profile.configFiles {
            let url = entry.hasPrefix("~") || entry.hasPrefix("/")
                ? URL(fileURLWithPath: (entry as NSString).expandingTildeInPath)
                : (directory ?? FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent(entry)
            if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) {
                found[entry] = String(text.prefix(limit))
            }
        }
        return found
    }
}

private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        if data.count < 400_000 { data.append(chunk) }
    }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}
