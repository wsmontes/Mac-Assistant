import Foundation
import AssistantCore

/// Lets other agents (Codex, Claude Code, anything that speaks MCP) work with Mac Assistant without touching its interface:
/// hand it a task, follow it, change it, read the result, say something to the user. The way back, Mac Assistant asking them,
/// is the `agent_ask` tool. Approvals are never exposed here, so another agent cannot approve its own request.
///
/// The app listens on loopback only, with a token kept in `bridge.json` (readable by this user only). The `assistant-mcp --bridge`
/// helper reads that file, so agents are configured once with a plain command and keep working across launches.
@MainActor
final class AgentBridge {
    private let server: ConductorServer
    private let tasks: TaskCenter
    private let voice: VoiceController

    static var supportFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant")
    }
    static var infoFile: URL { supportFolder.appendingPathComponent("bridge.json") }
    /// A path that stays the same wherever the app lives, for agents to be configured with.
    static var helperLink: URL { supportFolder.appendingPathComponent("bin/assistant-mcp") }

    private final class Link: @unchecked Sendable { weak var bridge: AgentBridge? }

    init(tasks: TaskCenter, voice: VoiceController) {
        self.tasks = tasks
        self.voice = voice
        let link = Link()
        server = ConductorServer(name: "mac-assistant", token: Self.storedToken(), preferredPort: 47821, tools: Self.tools) { name, arguments in
            await Self.call(link.bridge, name, arguments)
        }
        link.bridge = self
    }

    func start() async {
        do { try await server.start() } catch { return }
        let info: JSONValue = ["url": .string("http://127.0.0.1:\(server.port)/mcp"), "token": .string(server.token), "version": 1]
        try? FileManager.default.createDirectory(at: Self.supportFolder, withIntermediateDirectories: true)
        try? info.serialized(pretty: true).write(to: Self.infoFile, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.infoFile.path)
        linkHelper()
    }

    private static func storedToken() -> String {
        if let data = try? Data(contentsOf: infoFile), let info = try? JSONDecoder().decode(JSONValue.self, from: data),
           let token = info["token"]?.string, token.count >= 16 { return token }
        return UUID().uuidString + UUID().uuidString
    }

    private func linkHelper() {
        guard let helper = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("assistant-mcp"),
              FileManager.default.isExecutableFile(atPath: helper.path) else { return }
        let link = Self.helperLink
        try? FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: link)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
    }

    // MARK: Tools

    private nonisolated static func owns(_ bridge: AgentBridge, _ number: Int, _ agent: String) async -> Bool {
        await MainActor.run {
            if let task = bridge.tasks.task(number) { return AgentScope.canAccess(taskOrigin: task.origin, agent: agent) }
            return AgentScope.canAccess(taskOrigin: bridge.tasks.persistedOrigin(number), agent: agent)
        }
    }

    private nonisolated static func call(_ bridge: AgentBridge?, _ name: String, _ args: JSONValue) async -> JSONValue {
        guard let bridge else { return ["error": "Mac Assistant is shutting down."] }
        let agent = clean(args["from"]?.string)
        switch name {
        case "ask":
            guard let prompt = args["prompt"]?.string, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ["error": "prompt is required"] }
            let origin = agent
            let title = args["title"]?.string
            let started = await MainActor.run {
                bridge.tasks.execute("task_start", .object(["instructions": .string(prompt), "title": title.map { .string($0) } ?? .null, "origin": .string(origin)]))
            }
            let patience = min(max(args["wait_seconds"]?.int ?? 0, 0), 600)
            guard started["error"] == nil, patience > 0, let number = started["number"]?.int else { return started }
            return await wait(bridge, number: number, seconds: patience)
        case "tasks":
            let all = await MainActor.run { bridge.tasks.execute("task_list", [:]) }
            return .array((all.array ?? []).filter { AgentScope.canAccess(taskOrigin: $0["origin"]?.string, agent: agent) })
        case "task_result":
            guard let number = args["number"]?.int, await owns(bridge, number, agent) else { return ["error": "No such task in your scope."] }
            return await MainActor.run { bridge.tasks.execute("task_result", args) }
        case "task_wait":
            guard let number = args["number"]?.int else { return ["error": "number is required"] }
            guard await owns(bridge, number, agent) else { return ["error": "No such task in your scope."] }
            return await wait(bridge, number: number, seconds: min(max(args["seconds"]?.int ?? 60, 1), 600))
        case "task_steer", "task_stop":
            guard let number = args["number"]?.int, await owns(bridge, number, agent) else { return ["error": "No such task in your scope."] }
            return await MainActor.run { bridge.tasks.execute(name, args) }
        case "notify":
            let title = args["title"]?.string ?? "Mac Assistant"
            await MainActor.run { Notifier.post(id: UUID(), heading: title, body: args["body"]?.string ?? "") }
            return ["status": "sent"]
        case "speak":
            guard let text = args["text"]?.string, !text.isEmpty else { return ["error": "text is required"] }
            await MainActor.run { bridge.voice.say(text) }
            return ["status": "spoken"]
        case "remember":
            guard let text = args["text"]?.string, !text.isEmpty else { return ["error": "text is required"] }
            let origin = "agent:" + agent
            guard let note = try? MemoryStore().remember(text, tags: args["tags"]?.array?.compactMap(\.string) ?? [], origin: origin) else { return ["error": "could not save"] }
            return ["saved": true, "id": .string(note.id), "origin": .string(note.origin)]
        case "recall":
            return .array(MemoryStore().search(args["query"]?.string ?? "", limit: args["limit"]?.int ?? 10).map {
                ["id": .string($0.id), "text": .string($0.text), "tags": .array($0.tags.map { .string($0) }),
                 "origin": .string($0.origin)]
            })
        default:
            return ["error": .string("Unknown tool: \(name)")]
        }
    }

    /// Waits for a task to stop working, up to `seconds`. A task waiting for an approval will not finish by itself, so that ends the wait too.
    private nonisolated static func wait(_ bridge: AgentBridge, number: Int, seconds: Int) async -> JSONValue {
        let deadline = Date().addingTimeInterval(Double(seconds))
        while true {
            let result = await MainActor.run { bridge.tasks.execute("task_result", ["number": .number(Double(number))]) }
            guard result["error"] == nil else { return result }
            let state = result["state"]?.string ?? ""
            if !["running", "queued", "waiting_for_approval"].contains(state) { return result }
            if Date() >= deadline {
                let doing = await MainActor.run { bridge.tasks.task(number)?.line ?? "" }
                return ["number": .number(Double(number)), "state": "running", "doing": .string(doing),
                        "note": "Still working. Call task_wait again, or task_result later."]
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private nonisolated static func clean(_ name: String?) -> String {
        AgentScope.normalize(name)
    }

    private static let tools: [JSONValue] = {
        func tool(_ name: String, _ description: String, _ properties: [String: JSONValue] = [:], required: [String] = []) -> JSONValue {
            ["name": .string(name), "description": .string(description),
             "inputSchema": ["type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) })]]
        }
        let number: JSONValue = ["type": "integer", "description": "The task number returned by ask."]
        return [
            tool("ask", "Hand a task to Mac Assistant, the agent that works on the user's Mac: apps, files, browser, notifications, voice. It runs in the background and appears to the user as a bubble. Returns at once with a task number, or with the result if wait_seconds is set and the task finishes in time. Anything that changes something still needs the user's approval on the Mac.",
                 ["prompt": ["type": "string", "description": "A complete, self-contained instruction."],
                  "from": ["type": "string", "description": "Your name, such as codex or claude, so the user sees who asked."],
                  "title": ["type": "string", "description": "Three to six words naming the task."],
                  "wait_seconds": ["type": "integer", "description": "Wait this long for the result (0 to 600). Default 0: return at once."]],
                 required: ["prompt"]),
            tool("tasks", "List the tasks you created (scoped by your 'from' identity), with their state and what each is doing.",
                 ["from": ["type": "string", "description": "Your agent name. Same value used in ask."]]),
            tool("task_result", "State and result of one of your tasks.",
                 ["number": number, "from": ["type": "string", "description": "Your agent name."]], required: ["number"]),
            tool("task_wait", "Wait for one of your tasks to finish, up to a number of seconds.",
                 ["number": number, "seconds": ["type": "integer", "description": "1 to 600. Default 60."],
                  "from": ["type": "string", "description": "Your agent name."]], required: ["number"]),
            tool("task_steer", "Change one of your tasks that is running or finished: it continues from your new instruction, keeping what it learned.",
                 ["number": number, "instruction": ["type": "string", "description": "The full new instruction."],
                  "from": ["type": "string", "description": "Your agent name."]], required: ["number", "instruction"]),
            tool("task_stop", "Stop one of your running or queued tasks.",
                 ["number": number, "from": ["type": "string", "description": "Your agent name."]], required: ["number"]),
            tool("notify", "Show the user a macOS notification.", ["title": ["type": "string"], "body": ["type": "string"]], required: ["body"]),
            tool("speak", "Say something aloud to the user through Mac Assistant's voice. Use sparingly.", ["text": ["type": "string"]], required: ["text"]),
            tool("remember", "Save a durable fact or preference about the user in Mac Assistant's memory, which every agent can read. The origin records your agent name. Never save secrets.",
                 ["text": ["type": "string"], "tags": ["type": "array", "items": ["type": "string"]],
                  "from": ["type": "string", "description": "Your agent name, stored as the memory origin."]], required: ["text"]),
            tool("recall", "Search Mac Assistant's memory about the user, with each note's origin. An empty query returns the newest.",
                 ["query": ["type": "string"], "limit": ["type": "integer"]]),
        ]
    }()
}
