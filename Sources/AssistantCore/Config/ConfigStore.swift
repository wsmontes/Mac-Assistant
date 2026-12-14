import Foundation

/// One setting the app understands. The catalogue is what the assistant reads to learn what it can change.
public struct ConfigKey: Sendable {
    public enum Kind: String, Sendable { case bool, string, int, strings }
    public var path: String
    public var kind: Kind
    public var defaultValue: JSONValue
    public var summary: String
    public var allowed: [String]?
}

/// The app's configuration: one JSON file (`Config.json`) that the user, the app and the assistant all edit.
/// Known keys are type-checked. Anything under `custom.` is free-form, so new features can keep their own settings
/// without changing the app. `agents.<id>` holds external agent profiles.
public final class ConfigStore: @unchecked Sendable {
    public let file: URL
    private let lock = NSLock()

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/Config.json")
    }

    public static let catalogue: [ConfigKey] = [
        ConfigKey(path: "voice.enabled", kind: .bool, defaultValue: false, summary: "Listen for the wake phrase in the background (on-device, no tokens until the phrase is heard)."),
        ConfigKey(path: "voice.wakePhrases", kind: .strings, defaultValue: .array(WakeWordMatcher.defaultPhrases.map { .string($0) }), summary: "Phrases that wake the assistant."),
        ConfigKey(path: "voice.speakReplies", kind: .bool, defaultValue: true, summary: "Read answers aloud when the question was spoken."),
        ConfigKey(path: "voice.followUpSeconds", kind: .int, defaultValue: 120, summary: "How long a voice session stays open after the last thing said or done, so you can keep talking without the wake phrase. It also stays open while tasks are working."),
        ConfigKey(path: "voice.sensitivity", kind: .string, defaultValue: "normal", summary: "Microphone threshold.", allowed: ["low", "normal", "high"]),
        ConfigKey(path: "voice.language", kind: .string, defaultValue: "auto", summary: "Spoken language code such as pt or en, or auto."),
        ConfigKey(path: "voice.progressSeconds", kind: .int, defaultValue: 30, summary: "While a spoken task runs, say what it is doing after this many seconds of silence. 0 turns progress updates off."),
        ConfigKey(path: "voice.conductorModel", kind: .string, defaultValue: "", summary: "Model for the agent you talk to by voice, which hands work to background tasks. A fast one answers sooner. Empty uses the default model."),
        ConfigKey(path: "initiative.routinesEnabled", kind: .bool, defaultValue: true, summary: "Run scheduled routines."),
        ConfigKey(path: "initiative.quietHours", kind: .string, defaultValue: "", summary: "Hours when routines wait and nothing is spoken, like 22:00-07:00. Empty means never."),
        ConfigKey(path: "initiative.dailyRunBudget", kind: .int, defaultValue: 24, summary: "Most routine runs per day. Each run is a model call, so this caps the cost of acting on its own."),
        ConfigKey(path: "sync.remote", kind: .string, defaultValue: "", summary: "Private GitHub repository (owner/name) that stores settings, memory, routines and extensions. Created if missing."),
        ConfigKey(path: "sync.auto", kind: .bool, defaultValue: false, summary: "Sync with GitHub every 15 minutes while the app runs."),
        ConfigKey(path: "notifications.narrate", kind: .bool, defaultValue: true, summary: "Let the model write the text of notifications. Off uses plain fixed wording."),
        ConfigKey(path: "follow.mode", kind: .string, defaultValue: "glance", summary: "How closely to follow the assistant: quiet (only approvals and results), glance (adds menu bar and status), watch (also shows a live view of other apps it operates).", allowed: ["quiet", "glance", "watch"]),
        ConfigKey(path: "memory.enabled", kind: .bool, defaultValue: true, summary: "Give the assistant its saved memories at the start of each conversation."),
        ConfigKey(path: "memory.digestCharacters", kind: .int, defaultValue: 1500, summary: "Upper bound on memory text added to each conversation (controls token cost)."),
    ]

    public init(file: URL = ConfigStore.defaultFile) { self.file = file }

    // MARK: Reading

    public func document() -> [String: JSONValue] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    /// The stored value, else the key's default, else nil.
    public func get(_ path: String) -> JSONValue? {
        Self.value(at: path.split(separator: ".").map(String.init), in: .object(document()))
            ?? Self.catalogue.first { $0.path == path }?.defaultValue
    }

    public func bool(_ path: String) -> Bool { get(path)?.bool ?? false }
    public func int(_ path: String) -> Int { get(path)?.int ?? 0 }
    public func string(_ path: String) -> String { get(path)?.string ?? "" }
    public func strings(_ path: String) -> [String] { get(path)?.array?.compactMap(\.string) ?? [] }

    /// Every known key with its current value, for the assistant to read.
    public func describe() -> JSONValue {
        .array(Self.catalogue.map { key in
            var o: [String: JSONValue] = ["key": .string(key.path), "type": .string(key.kind.rawValue), "value": get(key.path) ?? .null,
                                          "default": key.defaultValue, "summary": .string(key.summary)]
            if let allowed = key.allowed { o["allowed"] = .array(allowed.map { .string($0) }) }
            return .object(o)
        })
    }

    // MARK: Writing

    public enum Writer: Sendable { case user, assistant }

    /// Settings the assistant may read but never change. They switch on the microphone, set what programs the app
    /// can run and how much it may spend on its own, so only the user decides them (in Settings or in the file).
    public static let assistantProtected: Set<String> = ["agents", "voice", "initiative"]

    /// Sets a value. Pass `.null` to go back to the default.
    public func set(_ path: String, _ value: JSONValue, as writer: Writer = .user) throws {
        let parts = path.split(separator: ".").map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else { throw ConfigError.invalid("Empty key.") }
        if writer == .assistant, Self.assistantProtected.contains(parts[0]) {
            throw ConfigError.invalid("\(path) can only be changed by the user. Ask them to change it in Mac Assistant's Settings.")
        }
        try validate(path, parts, value)
        lock.lock(); defer { lock.unlock() }
        var root = JSONValue.object(load())
        root = Self.assign(value, at: parts[...], in: root)
        try save(root.object ?? [:])
    }

    private func validate(_ path: String, _ parts: [String], _ value: JSONValue) throws {
        if value == .null { return }
        if parts[0] == "custom", parts.count > 1 { return }
        if parts[0] == "agents" {
            guard parts.count == 2 else { throw ConfigError.invalid("Set an agent as agents.<id> with a whole profile.") }
            let profile = try AgentProfile.decode(id: parts[1], from: value)
            _ = profile
            return
        }
        guard let key = Self.catalogue.first(where: { $0.path == path }) else {
            throw ConfigError.invalid("Unknown key \(path). Known keys: \(Self.catalogue.map(\.path).joined(separator: ", ")). Use custom.<name> for your own settings.")
        }
        switch (key.kind, value) {
        case (.bool, .bool): break
        case (.int, .number(let n)) where n == n.rounded(): break
        case (.string, .string(let s)):
            if let allowed = key.allowed, !allowed.contains(s) { throw ConfigError.invalid("\(path) must be one of \(allowed.joined(separator: ", ")).") }
        case (.strings, .array(let items)) where items.allSatisfy({ $0.string != nil }): break
        default: throw ConfigError.invalid("\(path) expects \(key.kind.rawValue).")
        }
    }

    private static func value(at parts: [String], in root: JSONValue) -> JSONValue? {
        var current: JSONValue? = root
        for part in parts { current = current?[part] }
        return current
    }

    private static func assign(_ value: JSONValue, at parts: ArraySlice<String>, in node: JSONValue) -> JSONValue {
        guard let head = parts.first else { return value }
        var object = node.object ?? [:]
        let rest = parts.dropFirst()
        if rest.isEmpty {
            if value == .null { object.removeValue(forKey: head) } else { object[head] = value }
        } else {
            object[head] = assign(value, at: rest, in: object[head] ?? .object([:]))
        }
        return .object(object)
    }

    private func load() -> [String: JSONValue] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode(JSONValue.self, from: data))?.object ?? [:]
    }

    private func save(_ document: [String: JSONValue]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(JSONValue.object(document).serialized(pretty: true).utf8).write(to: file, options: .atomic)
    }
}

public enum ConfigError: LocalizedError {
    case invalid(String)
    public var errorDescription: String? { if case .invalid(let m) = self { return m }; return nil }
}
