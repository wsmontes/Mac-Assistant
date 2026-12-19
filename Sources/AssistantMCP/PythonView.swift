import AssistantCore
import Foundation

/// Runs Python written by the assistant and keeps what it draws as a live page in the conversation.
enum PythonView {
    static let packages = ["numpy", "pandas", "matplotlib", "plotly", "scipy", "pillow", "networkx", "sympy", "seaborn"]
    static let maximumBytes = 40_000_000

    /// Where maviz.py and the offline JavaScript libraries live.
    static func resources() -> URL? {
        var candidates: [URL] = []
        if let custom = ProcessInfo.processInfo.environment["ASSISTANT_RESOURCES"], !custom.isEmpty {
            candidates.append(URL(fileURLWithPath: custom, isDirectory: true))
        }
        if let bundled = Bundle.main.resourceURL { candidates.append(bundled) }
        if let executable = Bundle.main.executableURL {
            let macos = executable.deletingLastPathComponent()
            candidates.append(macos.appendingPathComponent("../Resources", isDirectory: true))
            candidates.append(macos)
        }
        candidates.append(URL(fileURLWithPath: "/Applications/MacAssistant.app/Contents/Resources", isDirectory: true))
        let fm = FileManager.default
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("maviz.py").path) }?.standardizedFileURL
    }

    static var support: URL {
        if let custom = ProcessInfo.processInfo.environment["ASSISTANT_PYTHON"], !custom.isEmpty {
            return URL(fileURLWithPath: custom).standardizedFileURL
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/Python/venv", isDirectory: true)
    }

    static func systemPython() -> URL? {
        let fm = FileManager.default
        let names = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        return names.map { URL(fileURLWithPath: $0) }.first { fm.isExecutableFile(atPath: $0.path) }
    }

    static func executable(_ program: String) -> URL? {
        let fm = FileManager.default
        let roots = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        if program == "uv" {
            let local = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/uv")
            if fm.isExecutableFile(atPath: local.path) { return local }
        }
        if program == "python3", let found = systemPython() { return found }
        return roots.map { URL(fileURLWithPath: "\($0)/\(program)") }.first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// The managed environment, made the first time if needed. Without network or uv, the system Python is used.
    static func interpreter() async throws -> URL {
        let fm = FileManager.default
        let venv = support
        let python = venv.appendingPathComponent("bin/python")
        if fm.isExecutableFile(atPath: python.path) { return python }
        guard let uv = executable("uv"), let base = systemPython() else {
            guard let base = systemPython() else { throw ToolFailure(message: "No Python 3 was found on this Mac. Install the developer tools or Python.") }
            return base
        }
        try? fm.createDirectory(at: venv.deletingLastPathComponent(), withIntermediateDirectories: true)
        var env = ProcessInfo.processInfo.environment
        let paths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        env["PATH"] = (paths + [env["PATH"] ?? ""]).joined(separator: ":")
        if let made = try? await ProcessRunner.run(executable: uv, arguments: ["venv", "--python", base.path, venv.path], environment: env, timeout: 120),
           made.terminationStatus == 0, fm.isExecutableFile(atPath: python.path) {
            _ = try? await ProcessRunner.run(executable: uv, arguments: ["pip", "install", "--python", python.path] + packages, environment: env, timeout: 600)
        }
        if fm.isExecutableFile(atPath: python.path) { return python }
        return base
    }

    static func run(_ args: JSONValue) async throws -> JSONValue {
        guard let givenTitle = args["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !givenTitle.isEmpty else {
            throw ToolFailure(message: "Missing title.")
        }
        var code = args["code"]?.string ?? ""
        if code.isEmpty, let path = args["path"]?.string {
            let file = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            code = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
        guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ToolFailure(message: "Give code or path.") }
        guard let materials = Making.materials else { throw ToolFailure(message: "The Materials library could not be opened.") }
        guard let resources = resources() else { throw ToolFailure(message: "maviz.py was not found inside the app.") }

        let python = try await interpreter()
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("python-view-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let script = work.appendingPathComponent("view.py")
        let result = work.appendingPathComponent("result.json")
        try code.write(to: script, atomically: true, encoding: .utf8)

        var env = ProcessInfo.processInfo.environment
        let currentPath = env["PYTHONPATH"].map { "\(resources.path):\($0)" } ?? resources.path
        env["PYTHONPATH"] = currentPath
        env["ASSISTANT_VIEW_OUT"] = result.path
        env["ASSISTANT_RESOURCES"] = resources.path
        env["MPLBACKEND"] = "Agg"
        env["PYTHONIOENCODING"] = "utf-8"
        let timeout = min(max(args["timeout"]?.int ?? 60, 5), 300)

        let output = try await ProcessRunner.run(
            executable: python,
            arguments: [resources.appendingPathComponent("maviz.py").path, script.path],
            directory: work, environment: env, timeout: Double(timeout), maxOutputBytes: 400_000)

        if output.timedOut {
            throw ToolFailure(message: "The Python program did not finish in \(timeout) seconds.")
        }
        guard output.terminationStatus == 0 else {
            let detail = output.stderrText.isEmpty ? output.stdoutText : output.stderrText
            throw ToolFailure(message: "Python exited with \(output.terminationStatus):\n" + String(detail.suffix(4000)))
        }

        var document = ""
        var height = args["height"]?.int ?? 420
        var title = givenTitle
        var summary = args["summary"]?.string ?? ""
        if let data = try? Data(contentsOf: result),
           let saved = try? JSONDecoder().decode(JSONValue.self, from: data),
           let html = saved["html"]?.string, !html.isEmpty {
            document = html
            if let value = saved["height"]?.int { height = value }
            if let value = saved["title"]?.string, !value.isEmpty { title = value }
            if let value = saved["summary"]?.string, !value.isEmpty { summary = value }
        } else {
            let printed = output.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            if printed.hasPrefix("<") { document = printed }
        }
        guard !document.isEmpty else {
            let printed = output.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToolFailure(message: "The Python program finished without showing anything. Call maviz.show(...) with a figure, HTML or body." + (printed.isEmpty ? "" : "\nIt printed:\n" + String(printed.suffix(1200))))
        }
        guard document.utf8.count <= maximumBytes else {
            throw ToolFailure(message: "The page is too large to keep (\(document.utf8.count / 1_000_000) MB). Put data inline only when needed.")
        }
        height = min(max(height, 80), 4000)

        let item = try materials.keep(page: document, title: title, width: nil, height: height, summary: summary)
        var answer: [String: JSONValue] = [
            "material_id": .string(item.id),
            "title": .string(item.title),
            "height": .number(Double(height)),
            "version": .number(Double(item.version)),
            "embed": .string("```maviz \(item.id)```"),
            "note": .string("The user already sees a card for it below your answer. To show it live where you want inside the chat, put ```maviz \(item.id)``` on its own line in your answer (optional: ```maviz \(item.id) height=NNN``` overrides the height in points). Do not repeat its content."),
        ]
        let printed = output.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !printed.isEmpty { answer["stdout"] = .string(String(printed.suffix(2000))) }
        return .object(answer)
    }
}
