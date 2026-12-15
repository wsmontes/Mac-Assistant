import Foundation

/// A structured, local-only catalogue of the Mac environment and Mac Assistant's capabilities.
/// It reads known files and checks executable presence; it never scans the network and never changes anything.
public enum EnvironmentCatalog {
    public static func collect(toolNames: [String], config: ConfigStore, extensions: ExtensionStore, memory: MemoryStore,
                               tasks: TaskStore, routines: RoutineStore, processName: String = "assistant-mcp") -> JSONValue {
        let host = ProcessInfo.processInfo
        let support = config.file.deletingLastPathComponent()
        let fm = FileManager.default
        let profiles = ExternalAgents.profiles(config: config)
        let extensionInfos = extensions.list()
        let notes = memory.all()
        let taskRecords = tasks.all(limit: 1000)
        let routinesList = routines.all()

        var origins: [String: Int] = [:]
        for note in notes { origins[note.origin.isEmpty ? "unknown" : note.origin, default: 0] += 1 }
        var taskStates: [String: Int] = [:]
        for record in taskRecords { taskStates[record.state.rawValue, default: 0] += 1 }

        let engineRows: [JSONValue] = EngineID.allCases.map { engine in
            ["id": .string(engine.rawValue), "name": .string(engine.displayName), "available": .bool(engine.isAvailable)]
        }

        let agents: [JSONValue] = profiles.map { profile in
            ["id": .string(profile.id), "name": .string(profile.name), "installed": .bool(ExternalAgents.locate(profile.executable) != nil),
             "enabled": .bool(profile.enabled), "timeoutSeconds": .number(Double(profile.timeoutSeconds))]
        }

        let extensionRows: [JSONValue] = extensionInfos.map { info in
            ["id": .string(info.id), "name": .string(info.displayName), "valid": .bool(info.isValid),
             "problems": .number(Double(info.problems.count)),
             "windows": .array((info.manifest?.windows ?? []).map { .string($0.id) }),
             "tools": .array((info.manifest?.tools ?? []).map { .string($0.name) }),
             "automations": .array((info.manifest?.automations ?? []).map { .string($0.id) })]
        }

        let paths: [String: JSONValue] = [
            "support": .string(support.path),
            "config": .string(config.file.path),
            "memory": .string(memory.file.path),
            "tasks": .string(tasks.file.path),
            "routines": .string(routines.file.path),
            "extensions": .string(extensions.root.path),
            "bridgeInfoPresent": .bool(fm.fileExists(atPath: support.appendingPathComponent("bridge.json").path)),
            "syncFolderPresent": .bool(fm.fileExists(atPath: support.appendingPathComponent("Sync/.git").path)),
        ]

        let settings = config.describe()
        let architecture: String
        #if arch(arm64)
        architecture = "arm64"
        #elseif arch(x86_64)
        architecture = "x86_64"
        #else
        architecture = "unknown"
        #endif

        return [
            "schema": 1,
            "generatedAt": .string(ISO8601DateFormatter().string(from: Date())),
            "process": .string(processName),
            "app": ["version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"),
                    "bundleIdentifier": .string(Bundle.main.bundleIdentifier ?? "com.wsmontes.mac-assistant")],
            "host": ["operatingSystem": .string(host.operatingSystemVersionString),
                     "architecture": .string(architecture),
                     "locale": .string(Locale.current.identifier),
                     "preferredLanguages": .array(Locale.preferredLanguages.map { .string($0) })],
            "paths": .object(paths),
            "capabilities": .object([
                "mcp": .object(["tools": .array(toolNames.map { .string($0) }), "toolCount": .number(Double(toolNames.count))]),
                "memory": .object(["count": .number(Double(notes.count)), "byOrigin": .object(origins.mapValues { .number(Double($0)) })]),
                "tasks": .object(["count": .number(Double(taskRecords.count)), "byState": .object(taskStates.mapValues { .number(Double($0)) }),
                                  "queued": .number(Double(taskRecords.filter { $0.state == .queued }.count))]),
                "routines": .object(["count": .number(Double(routinesList.count)), "enabled": .number(Double(routinesList.filter(\.enabled).count))]),
                "extensions": .object(["count": .number(Double(extensionInfos.count)),
                                       "valid": .number(Double(extensionInfos.filter(\.isValid).count)),
                                       "invalid": .number(Double(extensionInfos.filter { !$0.isValid }.count))]),
                "transcription": .object(["engines": .array(engineRows)]),
                "sync": .object(["configured": .bool(!config.string("sync.remote").isEmpty), "auto": .bool(config.bool("sync.auto"))]),
                "voice": .object(["enabled": .bool(config.bool("voice.enabled")), "language": .string(config.string("voice.language")),
                                  "speakReplies": .bool(config.bool("voice.speakReplies"))]),
            ]),
            "agents": .array(agents),
            "extensions": .array(extensionRows),
            "settings": settings,
        ]
    }
}
