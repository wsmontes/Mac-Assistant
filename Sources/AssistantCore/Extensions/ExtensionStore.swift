import Foundation

public enum ExtensionError: LocalizedError {
    case invalid(String)
    case exists(String)
    case notFound(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let m), .exists(let m), .notFound(let m), .failed(let m): m
        }
    }
}

/// The extensions folder: finding, validating, creating and versioning extensions, and running their tools.
/// It knows nothing about windows, so the app and the tool server share it.
public struct ExtensionStore: Sendable {
    public let root: URL
    /// What a pipeline may use of the app itself: only things that read, or that make something new and can be undone.
    public static let appTools: Set<String> = ["material_save", "material_update", "material_read", "memory_recall", "notify_user", "speak"]

    public init(root: URL = ExtensionStore.defaultRoot) { self.root = root }

    public static var defaultRoot: URL {
        if let custom = ProcessInfo.processInfo.environment["ASSISTANT_EXTENSIONS_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/Extensions", isDirectory: true)
    }

    public var docsFile: URL { root.appendingPathComponent("EXTENSIONS.md") }
    public var schemaFile: URL { root.appendingPathComponent("extension.schema.json") }

    /// Per-extension folder for data that must survive updates.
    public func dataDirectory(for id: String) -> URL {
        root.deletingLastPathComponent().appendingPathComponent("ExtensionData/\(id)", isDirectory: true)
    }

    // MARK: Setup

    /// Creates the folder, refreshes the guide and schema, and starts the git history.
    public func bootstrap() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try ExtensionDocs.guide.write(to: docsFile, atomically: true, encoding: .utf8)
        try ExtensionSchema.json.write(to: schemaFile, atomically: true, encoding: .utf8)
        // On a new Mac git is a stub that opens Apple's installer. The history then starts with the first change instead.
        if !hasHistory, DeveloperTools.isInstalled { try startHistory() }
    }

    private var hasHistory: Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) }

    private func startHistory() throws {
        _ = try git(["init", "-q", "-b", "main"])
        try ".DS_Store\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try commit("Start extension history")
    }

    // MARK: Listing and validating

    public func list() -> [ExtensionInfo] {
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && !$0.lastPathComponent.hasPrefix("_") }
            .map(inspect)
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    public func info(id: String) throws -> ExtensionInfo {
        let dir = root.appendingPathComponent(id, isDirectory: true)
        guard Self.isValidID(id), FileManager.default.fileExists(atPath: dir.path) else { throw ExtensionError.notFound("No extension named \"\(id)\".") }
        return inspect(dir)
    }

    static func isValidID(_ id: String) -> Bool {
        id.range(of: "^[a-z][a-z0-9-]{1,39}$", options: .regularExpression) != nil
    }

    func inspect(_ directory: URL) -> ExtensionInfo {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL) else {
            return ExtensionInfo(directory: directory, manifest: nil, problems: ["manifest.json is missing."])
        }
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return ExtensionInfo(directory: directory, manifest: nil, problems: ["manifest.json is not valid JSON."])
        }
        var problems = JSONSchemaValidator(schema: ExtensionSchema.value).validate(json)
        let manifest = try? JSONDecoder().decode(ExtensionManifest.self, from: data)
        if let manifest { problems += semanticProblems(manifest, directory: directory) }
        return ExtensionInfo(directory: directory, manifest: problems.isEmpty ? manifest : nil, problems: problems)
    }

    private func semanticProblems(_ m: ExtensionManifest, directory: URL) -> [String] {
        var problems: [String] = []
        if m.id != directory.lastPathComponent { problems.append("/id: \"\(m.id)\" must equal the folder name \"\(directory.lastPathComponent)\".") }

        func inside(_ relative: String) -> URL? {
            guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
            return directory.appendingPathComponent(relative)
        }
        var seenWindows = Set<String>()
        for (i, w) in (m.windows ?? []).enumerated() {
            if !seenWindows.insert(w.id).inserted { problems.append("/windows/\(i)/id: duplicate window id \"\(w.id)\".") }
            guard let file = inside(w.entry) else { problems.append("/windows/\(i)/entry: must be a relative path inside the extension."); continue }
            if !FileManager.default.fileExists(atPath: file.path) { problems.append("/windows/\(i)/entry: \(w.entry) does not exist.") }
        }
        var seenTools = Set<String>()
        for (i, t) in (m.tools ?? []).enumerated() {
            if !seenTools.insert(t.name).inserted { problems.append("/tools/\(i)/name: duplicate tool name \"\(t.name)\".") }
        }
        var seenAutomations = Set<String>()
        for (i, a) in (m.automations ?? []).enumerated() {
            if !seenAutomations.insert(a.id).inserted { problems.append("/automations/\(i)/id: duplicate automation id \"\(a.id)\".") }
            var seenSteps = Set<String>()
            for (j, step) in a.steps.enumerated() {
                if !seenSteps.insert(step.id).inserted { problems.append("/automations/\(i)/steps/\(j)/id: duplicate step id \"\(step.id)\".") }
                if !step.tool.contains("/"), !seenTools.contains(step.tool) {
                    problems.append("/automations/\(i)/steps/\(j)/tool: \"\(step.tool)\" is not a tool of this extension.")
                }
            }
        }
        if !(m.tools ?? []).isEmpty || !(m.automations ?? []).isEmpty, !m.allPermissions.scripts { problems.append("/permissions/scripts: must be true because the extension has tools or automations.") }
        let home = NSHomeDirectory()
        for folder in m.allPermissions.folders {
            let path = (folder as NSString).expandingTildeInPath
            let standard = URL(fileURLWithPath: path).standardizedFileURL.path
            if ["/", home, "/Users", "/System", "/Library", "/private", "/Applications"].contains(standard) {
                problems.append("/permissions/folders: \"\(folder)\" is too broad. Name a specific folder.")
            }
        }
        return problems
    }

    // MARK: Creating

    @discardableResult
    public func create(id: String, name: String, description: String) throws -> URL {
        guard Self.isValidID(id) else { throw ExtensionError.invalid("The id must be lowercase letters, digits and hyphens, starting with a letter (2 to 40 characters).") }
        try bootstrap()
        let dir = root.appendingPathComponent(id, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: dir.path) else { throw ExtensionError.exists("An extension named \"\(id)\" already exists.") }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let manifest: JSONValue = [
            "$schema": "../extension.schema.json", "schema": 1, "id": .string(id), "name": .string(name), "version": "0.1.0",
            "description": .string(description), "icon": "square.grid.2x2",
            "windows": [["id": "main", "title": .string(name), "entry": "index.html", "width": 640, "height": 480]],
        ]
        try (manifest.serialized(pretty: true) + "\n").write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        let html = """
        <!doctype html>
        <meta charset="utf-8">
        <link rel="stylesheet" href="macassistant-ext://_system/theme.css">
        <title>\(Self.escape(name))</title>
        <body>
          <div class="stack">
            <div>
              <h1>\(Self.escape(name))</h1>
              <p class="muted">\(Self.escape(description))</p>
            </div>
            <div class="card stack">
              <div class="row"><input id="text" placeholder="Type something" style="flex:1"><button class="primary" id="save">Save</button></div>
              <div id="saved" class="muted small"></div>
            </div>
          </div>
          <script>
            const saved = document.getElementById('saved');
            async function load() { const v = await assistant.storage.get('text'); saved.textContent = v ? 'Saved: ' + v : 'Nothing saved yet.'; }
            document.getElementById('save').onclick = async () => {
              await assistant.storage.set('text', document.getElementById('text').value);
              load();
            };
            load();
          </script>
        </body>
        """
        try html.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try commit("Create \(id)")
        return dir
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: History

    public func commit(_ message: String) throws {
        if !hasHistory {
            guard DeveloperTools.isInstalled else {
                throw ExtensionError.failed("Extensions keep their history with git, which comes with Apple's free developer tools. Run `xcode-select --install` and ask the user to click Install in Apple's window, then try again.")
            }
            try startHistory()
        }
        _ = try git(["add", "-A"])
        let status = try git(["status", "--porcelain"])
        if status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        _ = try git(["commit", "-q", "-m", message])
    }

    public func history(id: String, limit: Int = 20) throws -> [(hash: String, date: String, message: String)] {
        guard Self.isValidID(id) else { throw ExtensionError.invalid("Invalid extension id.") }
        let out = try git(["log", "-n", String(limit), "--date=format:%Y-%m-%d %H:%M", "--pretty=format:%h\t%ad\t%s", "--", id])
        return out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            return parts.count == 3 ? (parts[0], parts[1], parts[2]) : nil
        }
    }

    public func revert(id: String, to commit: String) throws {
        guard Self.isValidID(id) else { throw ExtensionError.invalid("Invalid extension id.") }
        guard commit.range(of: "^[0-9a-f]{4,40}$", options: .regularExpression) != nil else { throw ExtensionError.invalid("Invalid version.") }
        try self.commit("Snapshot before reverting \(id)")
        _ = try git(["rm", "-rq", "--ignore-unmatch", "--", id])
        _ = try git(["checkout", commit, "--", id])
        try self.commit("Revert \(id) to \(commit)")
    }

    @discardableResult
    private func git(_ arguments: [String]) throws -> String {
        let output = try ProcessRunner.runSync(
            executable: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", root.path, "-c", "core.hooksPath=/dev/null", "-c", "user.name=Mac Assistant",
                        "-c", "user.email=assistant@localhost", "-c", "commit.gpgsign=false"] + arguments,
            timeout: 60,
            maxOutputBytes: 2_000_000
        )
        if output.timedOut { throw ExtensionError.failed("git \(arguments.first ?? "") timed out.") }
        guard output.terminationStatus == 0 else {
            let message = output.combinedText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExtensionError.failed("git \(arguments.first ?? ""): \(message)")
        }
        return output.stdoutText
    }

    // MARK: Running tools

    public func runTool(extension id: String, tool name: String, input: JSONValue) async throws -> JSONValue {
        let info = try self.info(id: id)
        guard let manifest = info.manifest else { throw ExtensionError.invalid("\(id) has problems: \(info.problems.joined(separator: " "))") }
        guard manifest.allPermissions.scripts else { throw ExtensionError.invalid("\(id) does not declare permissions.scripts.") }
        guard let tool = manifest.tools?.first(where: { $0.name == name }) else { throw ExtensionError.notFound("\(id) has no tool named \"\(name)\".") }

        var command = tool.command
        let local = info.directory.appendingPathComponent(command[0])
        let executableURL: URL
        if command[0].contains("/") || FileManager.default.fileExists(atPath: local.path) {
            executableURL = command[0].hasPrefix("/") ? URL(fileURLWithPath: command[0]) : local
            command.removeFirst()
        } else {
            executableURL = URL(fileURLWithPath: "/usr/bin/env")
        }
        let data = dataDirectory(for: id)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        var environment = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8",
            "ASSISTANT_EXTENSION_DIR": info.directory.path, "ASSISTANT_DATA_DIR": data.path,
        ]
        let timeout = Double(tool.timeoutSeconds ?? 60)
        let payload = (try? JSONEncoder().encode(input)) ?? Data("{}".utf8)
        let output: ProcessOutput
        var program = executableURL
        if manifest.sandbox == true {
            let folders = manifest.allPermissions.folders.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            let boxed = Sandbox.wrap(executableURL, command, writable: [data] + folders, network: !manifest.allPermissions.network.isEmpty)
            (program, command) = (boxed.executable, boxed.arguments)
            // The shared temporary folder is closed to it, so it gets one of its own.
            let scratch = data.appendingPathComponent("tmp", isDirectory: true)
            try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            environment["TMPDIR"] = scratch.path
            environment["PYTHONDONTWRITEBYTECODE"] = "1"
        }
        do {
            output = try await ProcessRunner.run(
                executable: program,
                arguments: command,
                directory: info.directory,
                environment: environment,
                stdin: payload,
                timeout: timeout,
                maxOutputBytes: 4_000_000
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ExtensionError.failed("Could not start \(tool.command[0]): \(error.localizedDescription)")
        }
        if output.timedOut {
            throw ExtensionError.failed("\(name) did not finish within \(Int(timeout)) seconds.")
        }
        if output.terminationStatus != 0 {
            let message = output.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExtensionError.failed(message.isEmpty ? "\(name) exited with status \(output.terminationStatus)." : String(message.suffix(1500)))
        }
        if let value = try? JSONDecoder().decode(JSONValue.self, from: output.stdout) { return value }
        return ["text": .string(output.stdoutText)]
    }
}
