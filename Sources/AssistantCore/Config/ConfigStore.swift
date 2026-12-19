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
        ConfigKey(path: "spend.dailyLimit", kind: .int, defaultValue: 0, summary: "US dollars a day. Once reached, routines and tasks handed over by other agents wait until tomorrow. What the user asks for still runs. 0 means no limit."),
        ConfigKey(path: "links.autoSend", kind: .bool, defaultValue: false, summary: "Let macassistant://ask?...&send=1 links send the question at once. Off, the link only fills it in and the user presses Return, because any web page can open a link."),
        ConfigKey(path: "history.enabled", kind: .bool, defaultValue: true, summary: "Keep conversations and transcripts on this Mac so they can be searched and continued after a restart."),
        ConfigKey(path: "memory.learn", kind: .bool, defaultValue: true, summary: "Now and then, when nothing else is going on, learn lasting facts and topics from what the user wrote in conversations. One model call, at most four times a day."),
        ConfigKey(path: "memory.recall", kind: .bool, defaultValue: true, summary: "Add pointers to related memories, conversations and materials to a message."),
        ConfigKey(path: "home.suggestions", kind: .bool, defaultValue: true, summary: "Suggest what to do next on the home page, from memory, recent work and, if allowed, names of recent files. A few model calls a day."),
        ConfigKey(path: "home.folders", kind: .string, defaultValue: "ask", summary: "Folders whose file names and dates may be used for suggestions, separated by commas (Documents, Desktop, Downloads). \"ask\" until the user decides, empty for none. Files are never opened."),
        ConfigKey(path: "monitors.review", kind: .bool, defaultValue: true, summary: "In Unsupervised mode, have a second model check a background task before calling it done, and send it back once if something is missing."),
        ConfigKey(path: "monitors.repair", kind: .bool, defaultValue: true, summary: "In Unsupervised mode, let the assistant repair tools it made when a monitor finds one broken. At most twice a day."),
        ConfigKey(path: "updates.check", kind: .bool, defaultValue: true, summary: "Ask GitHub once a day whether a newer version of Mac Assistant was released."),
        ConfigKey(path: "sync.remote", kind: .string, defaultValue: "", summary: "Private GitHub repository (owner/name) that stores settings, memory, routines and extensions. Created if missing."),
        ConfigKey(path: "sync.auto", kind: .bool, defaultValue: false, summary: "Sync with GitHub every 15 minutes while the app runs."),
        ConfigKey(path: "notifications.narrate", kind: .bool, defaultValue: true, summary: "Let the model write the text of notifications. Off uses plain fixed wording."),
        ConfigKey(path: "follow.mode", kind: .string, defaultValue: "glance", summary: "How closely to follow the assistant: quiet (only approvals and results), glance (adds menu bar and status), watch (also shows a live view of other apps it operates).", allowed: ["quiet", "glance", "watch"]),
        ConfigKey(path: "perception.enabled", kind: .bool, defaultValue: true, summary: "While the assistant operates a browser or window, observe only that target in the background and cache OCR/AX evidence plus an optional local UI-TARS suggestion. Suggestions never act."),
        ConfigKey(path: "perception.model", kind: .string, defaultValue: "ui-tars-1.5-7b", summary: "Local LM Studio model id for UI-TARS perception suggestions."),
        ConfigKey(path: "perception.endpoint", kind: .string, defaultValue: "http://127.0.0.1:1234/v1", summary: "Loopback-only LM Studio endpoint. Non-local endpoints are refused; cloud calls are not allowed."),
        ConfigKey(path: "perception.autoLoadModel", kind: .bool, defaultValue: true, summary: "Automatically load UI-TARS when the assistant starts observing a website/window if it is not loaded and no other model is loaded, with bounded context, TTL, memory headroom and ownership guards. Turn off for OCR/AX only."),
        ConfigKey(path: "perception.minAvailableMemoryGB", kind: .int, defaultValue: 5, summary: "Minimum available system memory (free + inactive + speculative + purgeable) required before auto-loading UI-TARS. Bounded 2–32 GiB; auto-load is skipped gracefully below it."),
        ConfigKey(path: "perception.unloadOwnedAfterSeconds", kind: .int, defaultValue: 120, summary: "After the last perception task ends, unload only a model this process loaded, only when it is the sole loaded model. 0 disables."),
        ConfigKey(path: "perception.inferenceTimeoutSeconds", kind: .int, defaultValue: 25, summary: "Local UI-TARS request timeout. Larger than 25s slows fallback without helping."),
        ConfigKey(path: "perception.debounceMilliseconds", kind: .int, defaultValue: 400, summary: "Quiet window before a changed page/window is captured and OCRed."),
        ConfigKey(path: "perception.minIntervalMilliseconds", kind: .int, defaultValue: 900, summary: "Minimum spacing between captured observations for one task."),
        ConfigKey(path: "perception.captureIntervalMilliseconds", kind: .int, defaultValue: 500, summary: "Frame sampling interval for the active target window (bounded 200–5000 ms)."),
        ConfigKey(path: "perception.maxAgeSeconds", kind: .int, defaultValue: 30, summary: "Cached evidence is marked stale after this age. Time is kept bounded."),
        ConfigKey(path: "perception.idleTimeoutSeconds", kind: .int, defaultValue: 180, summary: "Safety stop for observation with no new tool activity for this long."),
        ConfigKey(path: "perception.maxScopes", kind: .int, defaultValue: 4, summary: "Maximum simultaneous task-scoped observations (1–8)."),
        ConfigKey(path: "perception.maxTextCharacters", kind: .int, defaultValue: 4000, summary: "Upper bound on OCR/AX text kept per observation (bounded 500–12000)."),
        ConfigKey(path: "perception.contextTokens", kind: .int, defaultValue: 4096, summary: "LM Studio context length when auto-loading UI-TARS (bounded 1024–8192)."),
        ConfigKey(path: "perception.defaultBrowserApp", kind: .string, defaultValue: "Google Chrome", summary: "Browser app observed for browser tool events that do not name an app."),
        ConfigKey(path: "perception.browserDOMEnabled", kind: .bool, defaultValue: true, summary: "Read-only DOM/AX outline from the existing local omp browser relay for the explicitly targeted Chrome tab. Falls back to OCR/AX when absent or ambiguous."),
        ConfigKey(path: "perception.browserDOMTimeoutSeconds", kind: .int, defaultValue: 2, summary: "Timeout for the read-only browser DOM/outline probe (bounded 1–10 seconds)."),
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
    public static let assistantProtected: Set<String> = ["agents", "voice", "initiative", "links", "spend", "memory.learn", "home", "monitors"]

    /// Sets a value. Pass `.null` to go back to the default.
    public func set(_ path: String, _ value: JSONValue, as writer: Writer = .user) throws {
        let parts = path.split(separator: ".").map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else { throw ConfigError.invalid("Empty key.") }
        if writer == .assistant, Self.assistantProtected.contains(parts[0]) || Self.assistantProtected.contains(path) || (path == "memory" && value != .null) {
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
