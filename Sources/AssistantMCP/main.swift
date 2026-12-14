import Foundation
import AssistantCore

// MCP (Model Context Protocol) server over stdio. Exposes Mac Assistant's abilities to an agent.
// stdout carries protocol messages only; diagnostics go to stderr.

let settings = TranscriptionSettings(environment: ProcessInfo.processInfo.environment)
let version = "0.1.0"

func send(_ message: JSONValue) {
    guard let data = try? JSONEncoder().encode(message) else { return }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func log(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

// MARK: Tool catalogue

func schema(_ properties: [String: JSONValue], required: [String]) -> JSONValue {
    ["type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) })]
}
func prop(_ type: String, _ description: String) -> JSONValue { ["type": .string(type), "description": .string(description)] }
let formatsProp: JSONValue = ["type": "array", "items": ["type": "string", "enum": ["txt", "md", "html", "json", "csv", "srt"]],
                              "description": "Output formats. Default: txt, md, html, json."]

let tools: [JSONValue] = [
    ["name": "whatsapp_inspect",
     "description": "Read a WhatsApp chat export (a folder or .zip) and summarise it: title, participants, message count, date range, attachment counts and missing media. Does not transcribe or write anything.",
     "inputSchema": schema(["path": prop("string", "Folder or .zip holding the export (_chat.txt and media).")], required: ["path"]),
     "annotations": ["readOnlyHint": true, "destructiveHint": false]],
    ["name": "scan_folder",
     "description": "Walk a folder and all its subfolders and list WhatsApp exports and audio/video files found. Reads only file names.",
     "inputSchema": schema(["path": prop("string", "Folder to scan."), "limit": prop("integer", "Maximum files to list per group. Default 200.")], required: ["path"]),
     "annotations": ["readOnlyHint": true, "destructiveHint": false]],
    ["name": "transcribe_file",
     "description": "Transcribe one audio or video file with the engine chosen in Mac Assistant's Settings and return the text with timestamps. Writes nothing.",
     "inputSchema": schema(["path": prop("string", "Audio or video file."), "language": prop("string", "ISO code such as pt or en. Default: the app setting.")], required: ["path"]),
     "annotations": ["readOnlyHint": true, "destructiveHint": false]],
    ["name": "transcribe_folder",
     "description": "Transcribe every audio and video file in a folder and its subfolders and write one file per input into outputDir, mirroring the subfolder layout. Existing files are skipped unless overwrite is true. WhatsApp exports are not handled here; use whatsapp_export_timeline.",
     "inputSchema": schema([
        "path": prop("string", "Folder to read."), "outputDir": prop("string", "Folder to write transcripts into."),
        "formats": ["type": "array", "items": ["type": "string", "enum": ["txt", "srt", "vtt"]], "description": "Default: txt, srt."],
        "overwrite": prop("boolean", "Replace existing outputs. Default false."), "language": prop("string", "ISO code. Default: the app setting."),
     ], required: ["path", "outputDir"]),
     "annotations": ["readOnlyHint": false, "destructiveHint": false]],
    ["name": "whatsapp_export_timeline",
     "description": "Import a WhatsApp export, transcribe its voice notes and videos, merge everything into one chronological timeline and write it in the requested formats to outputDir. Existing files are skipped unless overwrite is true.",
     "inputSchema": schema([
        "path": prop("string", "Folder or .zip holding the export."), "outputDir": prop("string", "Folder to write the timeline files into."),
        "formats": formatsProp, "transcribe": prop("boolean", "Transcribe audio and video. Default true."),
        "overwrite": prop("boolean", "Replace existing outputs. Default false."), "language": prop("string", "ISO code. Default: the app setting."),
     ], required: ["path", "outputDir"]),
     "annotations": ["readOnlyHint": false, "destructiveHint": false]],
]

let extensions = ExtensionStore()
let extensionTools: [JSONValue] = [
    ["name": "extension_docs",
     "description": "Read this first when asked to build or change an app feature, window or tool. Returns the guide to Mac Assistant extensions: manifest format, window sandbox, the assistant JavaScript API, tools and workflow.",
     "inputSchema": schema([:], required: []),
     "annotations": ["readOnlyHint": true, "destructiveHint": false]],
    ["name": "extension_create",
     "description": "Create a new extension with a working starter window. Then edit its files, validate it and open it.",
     "inputSchema": schema(["id": prop("string", "Lowercase letters, digits and hyphens, for example notes-board."), "name": prop("string", "Name shown to the user."),
                            "description": prop("string", "One sentence about what it does.")], required: ["id", "name", "description"]),
     "annotations": ["readOnlyHint": false, "destructiveHint": false]],
    ["name": "extension_list",
     "description": "List installed extensions with their windows, tools and any problems.",
     "inputSchema": schema([:], required: []),
     "annotations": ["readOnlyHint": true, "destructiveHint": false]],
    ["name": "extension_validate",
     "description": "Check an extension's manifest and files. Returns every problem, each with a JSON pointer.",
     "inputSchema": schema(["id": prop("string", "Extension id.")], required: ["id"]),
     "annotations": ["readOnlyHint": true, "destructiveHint": false]],
    ["name": "extension_open_window",
     "description": "Show an extension's window to the user. The window reloads by itself whenever its files change.",
     "inputSchema": schema(["id": prop("string", "Extension id."), "window": prop("string", "Window id. Default: the first window.")], required: ["id"]),
     "annotations": ["readOnlyHint": false, "destructiveHint": false]],
    ["name": "extension_run_tool",
     "description": "Run one of an extension's tools with a JSON input and return its JSON output.",
     "inputSchema": schema(["id": prop("string", "Extension id."), "tool": prop("string", "Tool name."), "input": ["type": "object", "description": "JSON input for the tool."]], required: ["id", "tool"]),
     "annotations": ["readOnlyHint": false, "destructiveHint": false]],
    ["name": "automation_run",
     "description": "Run an extension's automation: its steps in order, once or for every file in a folder and its subfolders. Returns one result per pass.",
     "inputSchema": schema(["id": prop("string", "Extension id."), "automation": prop("string", "Automation id."), "input": ["type": "object", "description": "JSON input, available to steps as {{input.x}}."]], required: ["id", "automation"]),
     "annotations": ["readOnlyHint": false, "destructiveHint": false]],
    ["name": "extension_history",
     "description": "List saved versions of an extension, newest first. Every change is recorded automatically.",
     "inputSchema": schema(["id": prop("string", "Extension id."), "limit": prop("integer", "Default 20.")], required: ["id"]),
     "annotations": ["readOnlyHint": true, "destructiveHint": false]],
    ["name": "extension_revert",
     "description": "Restore an extension to an earlier version from extension_history. The current state is saved first, so this can be undone.",
     "inputSchema": schema(["id": prop("string", "Extension id."), "version": prop("string", "Version hash from extension_history.")], required: ["id", "version"]),
     "annotations": ["readOnlyHint": false, "destructiveHint": false]],
]

// MARK: Helpers

struct ToolFailure: Error { var message: String }

func url(_ args: JSONValue, _ key: String) throws -> URL {
    guard let path = args[key]?.string, !path.isEmpty else { throw ToolFailure(message: "Missing argument: \(key)") }
    let expanded = (path as NSString).expandingTildeInPath
    return URL(fileURLWithPath: expanded).standardizedFileURL
}

func engineAndLanguage(_ args: JSONValue) -> (TranscriptionEngine, String?) {
    var s = settings
    if let language = args["language"]?.string, !language.isEmpty { s.language = language }
    return (Engines.make(s), s.languageCode)
}

func progress(_ token: JSONValue?, _ done: Int, _ total: Int, _ message: String) {
    guard let token else { return }
    send(["jsonrpc": "2.0", "method": "notifications/progress",
          "params": ["progressToken": token, "progress": .number(Double(done)), "total": .number(Double(total)), "message": .string(message)]])
}

func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

func write(_ text: String, to url: URL, overwrite: Bool) throws -> Bool {
    if FileManager.default.fileExists(atPath: url.path), !overwrite { return false }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
    return true
}

func safeName(_ name: String) -> String {
    let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    return cleaned.isEmpty ? "timeline" : cleaned
}

// MARK: Tools

func runTool(_ name: String, _ args: JSONValue, progressToken: JSONValue?) async throws -> JSONValue {
    switch name {
    case "whatsapp_inspect":
        let export = try WhatsAppExport.open(try url(args, "path"))
        defer { if let t = export.temporaryFolder { try? FileManager.default.removeItem(at: t) } }
        let chat = try export.load()
        var counts: [String: Int] = [:]
        for a in chat.messages.compactMap(\.attachment) { counts[a.kind.rawValue, default: 0] += 1 }
        let missing = chat.messages.compactMap(\.attachment).filter { $0.kind.isTranscribable && $0.fileURL == nil }.count
        let dates = chat.messages.map(\.timestamp)
        return [
            "title": .string(chat.title),
            "messages": .number(Double(chat.messages.count)),
            "systemMessages": .number(Double(chat.messages.filter(\.isSystem).count)),
            "participants": .array(chat.participants.map { .string($0) }),
            "from": dates.min().map { .string(iso($0)) } ?? .null,
            "to": dates.max().map { .string(iso($0)) } ?? .null,
            "attachmentsByKind": .object(counts.mapValues { .number(Double($0)) }),
            "audioOrVideoMissingFromExport": .number(Double(missing)),
        ]

    case "scan_folder":
        let limit = args["limit"]?.int ?? 200
        let result = FolderScanner.scan([try url(args, "path")])
        return [
            "whatsappExports": .array(result.chats.prefix(limit).map { .string($0.path) }),
            "whatsappExportCount": .number(Double(result.chats.count)),
            "mediaFiles": .array(result.media.prefix(limit).map { .string($0.path) }),
            "mediaFileCount": .number(Double(result.media.count)),
            "otherFilesIgnored": .number(Double(result.skippedCount)),
        ]

    case "transcribe_file":
        let (engine, language) = engineAndLanguage(args)
        let segments = try await engine.transcribe(fileURL: try url(args, "path"), language: language)
        let text = segments.map(\.text).joined(separator: " ")
        let limit = 20_000
        return [
            "engine": .string(engine.displayName),
            "text": .string(String(text.prefix(limit))),
            "truncated": .bool(text.count > limit),
            "segments": .array(segments.prefix(400).map { ["start": .number($0.start), "end": .number($0.end), "text": .string($0.text)] }),
        ]

    case "transcribe_folder":
        let root = try url(args, "path"), out = try url(args, "outputDir")
        let overwrite = args["overwrite"]?.bool ?? false
        let formats = (args["formats"]?.array?.compactMap(\.string) ?? ["txt", "srt"]).compactMap(OutputFormat.init(rawValue:))
        let (engine, language) = engineAndLanguage(args)
        let files = FolderScanner.scan([root]).media
        var written: [JSONValue] = [], skipped = 0
        var failures: [String: JSONValue] = [:]
        for (index, file) in files.enumerated() {
            progress(progressToken, index, files.count, file.lastPathComponent)
            let relative = file.deletingLastPathComponent().path.replacingOccurrences(of: root.path, with: "")
            let folder = out.appendingPathComponent(relative)
            let base = file.deletingPathExtension().lastPathComponent
            if !overwrite, formats.allSatisfy({ FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(base).\($0.fileExtension)").path) }) {
                skipped += 1; continue
            }
            do {
                let segments = try await engine.transcribe(fileURL: file, language: language)
                for format in formats where try write(format.render(segments), to: folder.appendingPathComponent("\(base).\(format.fileExtension)"), overwrite: overwrite) {
                    written.append(.string(folder.appendingPathComponent("\(base).\(format.fileExtension)").path))
                }
            } catch {
                failures[file.path] = .string(error.localizedDescription)
            }
        }
        return ["engine": .string(engine.displayName), "inputFiles": .number(Double(files.count)), "filesWritten": .array(written),
                "skippedBecauseTheyExist": .number(Double(skipped)), "failures": .object(failures)]

    case "whatsapp_export_timeline":
        let out = try url(args, "outputDir")
        let overwrite = args["overwrite"]?.bool ?? false
        let formats = (args["formats"]?.array?.compactMap(\.string) ?? ["txt", "md", "html", "json"]).compactMap(TimelineFormat.init(rawValue:))
        let export = try WhatsAppExport.open(try url(args, "path"))
        defer { if let t = export.temporaryFolder { try? FileManager.default.removeItem(at: t) } }
        let chat = try export.load()

        var transcripts: [String: [Segment]] = [:]
        var failures: [String: String] = [:]
        if args["transcribe"]?.bool ?? true {
            let (engine, language) = engineAndLanguage(args)
            var seen = Set<String>()
            let targets = chat.attachmentsToTranscribe.filter { seen.insert($0.fileName ?? "").inserted }
            for (index, attachment) in targets.enumerated() {
                guard let name = attachment.fileName, let file = attachment.fileURL else { continue }
                progress(progressToken, index, targets.count, name)
                do { transcripts[name] = try await engine.transcribe(fileURL: file, language: language) }
                catch { failures[name] = error.localizedDescription }
            }
        }
        let timeline = Timeline(chat: chat, transcripts: transcripts, failures: failures)
        var written: [JSONValue] = [], skipped: [JSONValue] = []
        for format in formats {
            let target = out.appendingPathComponent("\(safeName(chat.title)).\(format.fileExtension)")
            if try write(format.render(timeline), to: target, overwrite: overwrite) { written.append(.string(target.path)) }
            else { skipped.append(.string(target.path)) }
        }
        return ["title": .string(chat.title), "messages": .number(Double(chat.messages.count)),
                "voiceNotesTranscribed": .number(Double(transcripts.count)),
                "transcriptionFailures": .object(failures.mapValues { .string($0) }),
                "filesWritten": .array(written), "skippedBecauseTheyExist": .array(skipped)]

    case "extension_docs":
        try extensions.bootstrap()
        return ["guideFile": .string(extensions.docsFile.path), "schemaFile": .string(extensions.schemaFile.path),
                "extensionsFolder": .string(extensions.root.path), "guide": .string(ExtensionDocs.guide)]

    case "extension_create":
        guard let id = args["id"]?.string, let title = args["name"]?.string else { throw ToolFailure(message: "Missing id or name.") }
        let dir = try extensions.create(id: id, name: title, description: args["description"]?.string ?? "")
        return ["directory": .string(dir.path), "files": ["manifest.json", "index.html"],
                "next": "Edit the files, run extension_validate, then extension_open_window."]

    case "extension_list":
        return .array(extensions.list().map { info in
            ["id": .string(info.id), "name": .string(info.displayName), "valid": .bool(info.isValid),
             "problems": .array(info.problems.map { .string($0) }),
             "windows": .array((info.manifest?.windows ?? []).map { .string($0.id) }),
             "tools": .array((info.manifest?.tools ?? []).map { .string($0.name) }),
             "automations": .array((info.manifest?.automations ?? []).map { .string($0.id) })]
        })

    case "extension_validate":
        let info = try extensions.info(id: args["id"]?.string ?? "")
        return ["valid": .bool(info.isValid), "problems": .array(info.problems.map { .string($0) })]

    case "extension_open_window":
        let info = try extensions.info(id: args["id"]?.string ?? "")
        guard info.isValid, let manifest = info.manifest else { throw ToolFailure(message: "Fix these first: " + info.problems.joined(separator: " ")) }
        guard let window = args["window"]?.string ?? manifest.windows?.first?.id else { throw ToolFailure(message: "\(info.id) has no windows.") }
        guard manifest.windows?.contains(where: { $0.id == window }) == true else { throw ToolFailure(message: "\(info.id) has no window \"\(window)\".") }
        var components = URLComponents()
        components.scheme = "macassistant"
        components.host = "open-window"
        components.queryItems = [URLQueryItem(name: "extension", value: info.id), URLQueryItem(name: "window", value: window)]
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = [components.string ?? ""]
        try open.run(); open.waitUntilExit()
        guard open.terminationStatus == 0 else { throw ToolFailure(message: "Mac Assistant could not be reached.") }
        return ["requested": true, "extension": .string(info.id), "window": .string(window)]

    case "extension_run_tool":
        return try await extensions.runTool(extension: args["id"]?.string ?? "", tool: args["tool"]?.string ?? "", input: args["input"] ?? [:])

    case "automation_run":
        let runs = try await extensions.runAutomation(extension: args["id"]?.string ?? "", automation: args["automation"]?.string ?? "", input: args["input"] ?? [:])
        let results: [JSONValue] = runs.map { run in
            var o: [String: JSONValue] = ["steps": .object(run.steps)]
            if let item = run.item { o["item"] = .string(item) }
            if let error = run.error { o["error"] = .string(error) }
            return .object(o)
        }
        return ["passes": .number(Double(runs.count)), "failed": .number(Double(runs.filter { $0.error != nil }.count)), "results": .array(results)]

    case "extension_history":
        let entries = try extensions.history(id: args["id"]?.string ?? "", limit: args["limit"]?.int ?? 20)
        return .array(entries.map { ["version": .string($0.hash), "date": .string($0.date), "change": .string($0.message)] })

    case "extension_revert":
        try extensions.revert(id: args["id"]?.string ?? "", to: args["version"]?.string ?? "")
        return ["reverted": true]

    default:
        throw ToolFailure(message: "Unknown tool: \(name)")
    }
}

// MARK: Protocol loop

while let line = readLine(strippingNewline: true) {
    guard !line.isEmpty, let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { continue }
    guard let method = message["method"]?.string else { continue }
    let id = message["id"]
    let params = message["params"] ?? .null

    func reply(_ result: JSONValue) { if let id { send(["jsonrpc": "2.0", "id": id, "result": result]) } }
    func fail(_ code: Int, _ text: String) { if let id { send(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(text)]]) } }

    switch method {
    case "initialize":
        reply(["protocolVersion": params["protocolVersion"] ?? "2024-11-05",
               "capabilities": ["tools": [:]],
               "serverInfo": ["name": "mac-assistant", "version": .string(version)]])
    case "ping":
        reply([:])
    case "tools/list":
        reply(["tools": .array(tools + extensionTools)])
    case "tools/call":
        let name = params["name"]?.string ?? ""
        do {
            let result = try await runTool(name, params["arguments"] ?? [:], progressToken: params["_meta"]?["progressToken"])
            reply(["content": [["type": "text", "text": .string(result.serialized(pretty: true))]], "isError": false])
        } catch {
            let text = (error as? ToolFailure)?.message ?? error.localizedDescription
            reply(["content": [["type": "text", "text": .string(text)]], "isError": true])
        }
    default:
        if id != nil { fail(-32601, "Method not found: \(method)") }
    }
}
