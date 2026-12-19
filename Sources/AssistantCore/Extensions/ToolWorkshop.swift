import Foundation

/// Where the assistant makes its own tools. A tool is only added after it passes the whole line, in order:
///
/// 1. **Form**: name, description, input schema, language and size.
/// 2. **Syntax**: the language's own checker reads the code.
/// 3. **Trial**: its tests run in a sandbox without network, in an empty folder.
/// 4. **Publish**: it becomes an extension with its own history, and appears among the assistant's tools at once.
///
/// A tool that fails at any point leaves nothing behind, and a new version that fails leaves the old one working. Its first real use still
/// goes through the user's approval, like any extension, unless the mode asks nothing.
public struct ToolWorkshop: Sendable {
    public struct Trial: Sendable {
        public var input: JSONValue
        /// Values that must be in the answer. Objects are compared field by field, so extra fields are fine.
        public var expect: JSONValue?
        public init(input: JSONValue, expect: JSONValue?) { self.input = input; self.expect = expect }
    }

    public struct Design: Sendable {
        public var name: String
        public var description: String
        public var language: String
        public var code: String
        public var inputSchema: JSONValue
        public var trials: [Trial]
        public var network: [String]
        public var folders: [String]
        public var timeout: Int
        public init(name: String, description: String, language: String, code: String, inputSchema: JSONValue, trials: [Trial],
                    network: [String] = [], folders: [String] = [], timeout: Int = 60) {
            self.name = name; self.description = description; self.language = language; self.code = code; self.inputSchema = inputSchema
            self.trials = trials; self.network = network; self.folders = folders; self.timeout = timeout
        }
    }

    public struct Report: Sendable {
        public var passed: Bool
        public var stage: String
        public var details: [String]
    }

    static let prefix = "tool-"
    static let languages: [String: (file: String, command: [String], check: [String])] = [
        "python": ("tool.py", ["python3", "tool.py"], ["python3", "-c", "import ast,sys; ast.parse(open('tool.py', encoding='utf-8').read(), 'tool.py')"]),
        "javascript": ("tool.mjs", ["node", "tool.mjs"], ["node", "--check", "tool.mjs"]),
        "bash": ("tool.sh", ["/bin/bash", "tool.sh"], ["/bin/bash", "-n", "tool.sh"]),
    ]

    public let store: ExtensionStore
    public init(store: ExtensionStore) { self.store = store }

    public static func extensionID(for name: String) -> String { prefix + name.replacingOccurrences(of: "_", with: "-") }

    static func isName(_ text: String) -> Bool { text.range(of: "^[a-z][a-z0-9]*(_[a-z0-9]+)*$", options: .regularExpression) != nil && (2...31).contains(text.count) }

    // MARK: The line

    public func make(_ design: Design) async throws -> Report {
        if let problem = form(design) { return Report(passed: false, stage: "form", details: problem) }
        let language = Self.languages[design.language]!
        let fm = FileManager.default
        let bench = fm.temporaryDirectory.appendingPathComponent("workshop-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: bench) }
        try fm.createDirectory(at: bench, withIntermediateDirectories: true)
        try design.code.write(to: bench.appendingPathComponent(language.file), atomically: true, encoding: .utf8)

        let syntax = try await run(language.check, in: bench, input: nil, timeout: 20)
        guard syntax.terminationStatus == 0, !syntax.timedOut else { return Report(passed: false, stage: "syntax", details: [String(syntax.combinedText.suffix(1500))]) }

        let trial = await attempt(design.trials, command: language.command, in: bench, timeout: Double(design.timeout))
        guard trial.passed else { return trial }

        try publish(design, file: language.file, command: language.command)
        return Report(passed: true, stage: "published", details: trial.details)
    }

    private func form(_ design: Design) -> [String]? {
        var problems: [String] = []
        if !Self.isName(design.name) { problems.append("name: use 2 to 31 lowercase letters, digits and underscores, starting with a letter.") }
        if !(10...300).contains(design.description.count) { problems.append("description: say what it does and when to use it, in 10 to 300 characters.") }
        if Self.languages[design.language] == nil { problems.append("language: use one of \(Self.languages.keys.sorted().joined(separator: ", ")).") }
        if design.code.isEmpty || design.code.utf8.count > 200_000 { problems.append("code: write up to 200 KB.") }
        if design.inputSchema["type"]?.string != "object" { problems.append("input_schema: must be a JSON Schema of type object.") }
        if design.trials.isEmpty { problems.append("tests: give at least one, with an input and what to expect.") }
        if !design.trials.isEmpty, design.network.isEmpty, !design.trials.contains(where: { $0.expect != nil && $0.expect != .null }) { problems.append("tests: at least one needs expect, or nothing is really checked.") }
        if !(1...600).contains(design.timeout) { problems.append("timeout: 1 to 600 seconds.") }
        for host in design.network where host.range(of: "^[a-z0-9.-]+$", options: .regularExpression) == nil { problems.append("network: \(host) is not a host name.") }
        return problems.isEmpty ? nil : problems
    }

    private func attempt(_ trials: [Trial], command: [String], in folder: URL, timeout: Double) async -> Report {
        var details: [String] = []
        for (number, trial) in trials.prefix(10).enumerated() {
            let label = "test \(number + 1)"
            do {
                let output = try await run(command, in: folder, input: trial.input, timeout: min(timeout, 30))
                if output.timedOut { return Report(passed: false, stage: "trial", details: details + ["\(label): did not finish in time."]) }
                guard output.terminationStatus == 0 else {
                    return Report(passed: false, stage: "trial", details: details + ["\(label): exit \(output.terminationStatus). \(output.stderrText.suffix(1200))", "Tests run without network and can only write in their own folder."])
                }
                guard let answer = try? JSONDecoder().decode(JSONValue.self, from: output.stdout) else {
                    return Report(passed: false, stage: "trial", details: details + ["\(label): the answer was not JSON: \(output.stdoutText.prefix(400))"])
                }
                if let expect = trial.expect, expect != .null, !Self.matches(answer, expect) {
                    return Report(passed: false, stage: "trial", details: details + ["\(label): expected \(expect.serialized()) and got \(String(answer.serialized().prefix(600)))"])
                }
                details.append("\(label): passed")
            } catch { return Report(passed: false, stage: "trial", details: details + ["\(label): \(error.localizedDescription)"]) }
        }
        return Report(passed: true, stage: "trial", details: details)
    }

    static func matches(_ answer: JSONValue, _ expect: JSONValue) -> Bool {
        switch (answer, expect) {
        case (.object(let a), .object(let e)): e.allSatisfy { key, value in a[key].map { matches($0, value) } ?? false }
        case (.array(let a), .array(let e)): a.count == e.count && zip(a, e).allSatisfy { matches($0, $1) }
        // A list against an object reads as "these values must be somewhere in the answer".
        case (.object(let a), .array(let e)): !e.isEmpty && e.allSatisfy { value in a.values.contains { matches($0, value) } }
        case (.number(let a), .number(let e)): abs(a - e) <= max(1e-9, abs(e) * 1e-9)
        default: answer == expect
        }
    }

    private func run(_ command: [String], in folder: URL, input: JSONValue?, timeout: Double) async throws -> ProcessOutput {
        let program = command[0].hasPrefix("/") ? URL(fileURLWithPath: command[0]) : URL(fileURLWithPath: "/usr/bin/env")
        let arguments = command[0].hasPrefix("/") ? Array(command.dropFirst()) : command
        let boxed = Sandbox.wrap(program, arguments, writable: [folder], network: false)
        return try await ProcessRunner.run(executable: boxed.executable, arguments: boxed.arguments, directory: folder,
                                           environment: ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": folder.path, "TMPDIR": folder.path, "LANG": "en_US.UTF-8",
                                                         "PYTHONDONTWRITEBYTECODE": "1", "ASSISTANT_EXTENSION_DIR": folder.path, "ASSISTANT_DATA_DIR": folder.path],
                                           stdin: input.map { Data($0.serialized().utf8) } ?? Data(), timeout: timeout, maxOutputBytes: 1_000_000)
    }

    private func publish(_ design: Design, file: String, command: [String]) throws {
        try store.bootstrap()
        let id = Self.extensionID(for: design.name)
        let folder = store.root.appendingPathComponent(id, isDirectory: true)
        let old = (try? store.info(id: id))?.manifest
        let fm = FileManager.default
        // Built beside and then swapped, so nobody ever sees half a tool. The folder name starts with "_", which the list skips.
        let next = store.root.appendingPathComponent("_next-\(id)", isDirectory: true)
        try? fm.removeItem(at: next)
        try fm.createDirectory(at: next, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: next) }
        let version = (old?.version.split(separator: ".").compactMap { Int($0) }).flatMap { $0.count == 3 ? "\($0[0]).\($0[1] + 1).0" : nil } ?? "1.0.0"
        let manifest: JSONValue = [
            "schema": 1, "id": .string(id), "name": .string(design.name.replacingOccurrences(of: "_", with: " ").capitalized), "version": .string(version),
            "description": .string(design.description), "icon": "wrench.and.screwdriver", "sandbox": true,
            "permissions": ["scripts": true, "network": .array(design.network.map { .string($0) }), "folders": .array(design.folders.map { .string($0) })],
            "tools": [["name": .string(design.name), "description": .string(design.description), "command": .array(command.map { .string($0) }),
                       "inputSchema": design.inputSchema, "timeoutSeconds": .number(Double(design.timeout))]],
        ]
        try manifest.serialized(pretty: true).write(to: next.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try design.code.write(to: next.appendingPathComponent(file), atomically: true, encoding: .utf8)
        let tests: JSONValue = .array(design.trials.map { ["input": $0.input, "expect": $0.expect ?? .null] })
        try tests.serialized(pretty: true).write(to: next.appendingPathComponent("tests.json"), atomically: true, encoding: .utf8)
        if fm.fileExists(atPath: folder.path) { _ = try fm.replaceItemAt(folder, withItemAt: next) } else { try fm.moveItem(at: next, to: folder) }
        let info = try store.info(id: id)
        guard info.isValid else {
            if old == nil { try? fm.removeItem(at: folder) }
            throw ExtensionError.invalid(info.problems.joined(separator: " "))
        }
        try store.commit("\(old == nil ? "Make" : "Improve") \(id) \(version)")
    }

    // MARK: After it exists

    /// Runs a made tool's own tests again, in the sandbox.
    public func retest(_ id: String) async throws -> Report {
        let info = try store.info(id: id)
        guard let tool = info.manifest?.tools?.first, let data = try? Data(contentsOf: info.directory.appendingPathComponent("tests.json")),
              let tests = (try? JSONDecoder().decode(JSONValue.self, from: data))?.array else { throw ExtensionError.notFound("\(id) has no tests.") }
        let bench = FileManager.default.temporaryDirectory.appendingPathComponent("workshop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bench) }
        try FileManager.default.copyItem(at: info.directory, to: bench)
        return await attempt(tests.map { Trial(input: $0["input"] ?? [:], expect: $0["expect"]) }, command: tool.command, in: bench, timeout: Double(tool.timeoutSeconds ?? 60))
    }

    public func made() -> [ExtensionInfo] { store.list().filter { $0.id.hasPrefix(Self.prefix) } }

    /// Joins existing tools into one: each step feeds the next.
    public func join(name: String, description: String, steps: JSONValue, inputSchema: JSONValue, folder: JSONValue?) throws -> ExtensionInfo {
        guard Self.isName(name) else { throw ExtensionError.invalid("name: use lowercase letters, digits and underscores.") }
        try store.bootstrap()
        for step in steps.array ?? [] {
            let target = step["tool"]?.string ?? ""
            let parts = target.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw ExtensionError.invalid("Step \(step["id"]?.string ?? "?"): tool must be \"extension-id/tool\" or \"app/tool\".") }
            if parts[0] == "app" {
                guard ExtensionStore.appTools.contains(parts[1]) else { throw ExtensionError.invalid("\(target) cannot be used in a pipeline. From the app: \(ExtensionStore.appTools.sorted().joined(separator: ", ")).") }
            } else if try store.info(id: parts[0]).manifest?.tools?.contains(where: { $0.name == parts[1] }) != true { throw ExtensionError.notFound("There is no tool \(target).") }
        }
        let id = Self.extensionID(for: name), dir = store.root.appendingPathComponent(id, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: dir.path) else { throw ExtensionError.exists("\(name) already exists. Choose another name or remove it first.") }
        var automation: [String: JSONValue] = ["id": "run", "name": .string(name), "description": .string(String(description.prefix(300))), "inputSchema": inputSchema, "steps": steps]
        if let folder, folder != .null { automation["batch"] = folder }
        let manifest: JSONValue = ["schema": 1, "id": .string(id), "name": .string(name.replacingOccurrences(of: "_", with: " ").capitalized), "version": "1.0.0", "description": .string(String(description.prefix(300))),
                                   "icon": "arrow.triangle.branch", "permissions": ["scripts": true], "automations": [.object(automation)]]
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try manifest.serialized(pretty: true).write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        let info = try store.info(id: id)
        guard info.isValid else { try? FileManager.default.removeItem(at: dir); throw ExtensionError.invalid(info.problems.joined(separator: " ")) }
        try store.commit("Join \(id)")
        return info
    }

    public func remove(_ id: String) throws {
        guard id.hasPrefix(Self.prefix) else { throw ExtensionError.invalid("Only tools made here can be removed this way.") }
        let info = try store.info(id: id)
        try FileManager.default.trashItem(at: info.directory, resultingItemURL: nil)
        try store.commit("Remove \(id)")
    }

    // MARK: As tools of their own

    /// The name a tool has among the assistant's tools: "my_clean_csv" is the extension "tool-clean-csv". One always gives the other,
    /// so the approval of the extension can be checked from the name alone.
    static let callPrefix = "my_"
    public static func callName(_ id: String) -> String { callPrefix + id.dropFirst(prefix.count).replacingOccurrences(of: "-", with: "_") }
    public static func extensionID(callName: String) -> String? {
        callName.hasPrefix(callPrefix) && callName.count > callPrefix.count ? extensionID(for: String(callName.dropFirst(callPrefix.count))) : nil
    }

    /// Everything the assistant made, described as ordinary tools. Extensions the user has stay behind `extension_run_tool`.
    public func catalogue() -> [JSONValue] {
        made().compactMap { info -> JSONValue? in
            guard info.isValid, let manifest = info.manifest else { return nil }
            if let tool = manifest.tools?.first {
                return ["name": .string(Self.callName(info.id)), "description": .string(tool.description + " (a tool you made)"),
                        "inputSchema": tool.inputSchema ?? ["type": "object"], "annotations": ["readOnlyHint": false, "destructiveHint": false]]
            }
            guard let automation = manifest.automations?.first else { return nil }
            return ["name": .string(Self.callName(info.id)), "description": .string((automation.description ?? automation.name) + " (a pipeline you made)"),
                    "inputSchema": automation.inputSchema ?? ["type": "object"], "annotations": ["readOnlyHint": false, "destructiveHint": false]]
        }
    }
}

/// How each made tool has done so far, kept so the monitors can notice one that stopped working.
public final class ToolRecord: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable { public var runs = 0; public var failures = 0; public var inARow = 0; public var last: Date?; public var lastError: String? }
    private let file: URL
    private let lock = NSLock()
    public static var defaultFile: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/ToolRecord.json") }
    public init(file: URL = ToolRecord.defaultFile) { self.file = file }
    public func all() -> [String: Entry] { lock.withLock { load() } }
    private func load() -> [String: Entry] { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:] }
    public func note(_ id: String, error: String?) {
        lock.withLock {
            var all = load(), entry = all[id] ?? Entry()
            entry.runs += 1
            entry.last = Date()
            if let error { entry.failures += 1; entry.inARow += 1; entry.lastError = String(error.prefix(300)) } else { entry.inARow = 0; entry.lastError = nil }
            all[id] = entry
            if let data = try? JSONEncoder().encode(all) { try? data.write(to: file, options: .atomic) }
        }
    }
}
