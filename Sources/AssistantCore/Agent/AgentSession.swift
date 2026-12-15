import Foundation
import Observation

public struct PermissionOption: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var kind: String
}

public struct AgentModel: Equatable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
}

/// One line of the assistant's transcript.
@MainActor @Observable
public final class AgentEntry: Identifiable {
    public enum Kind { case user, assistant, tool, permission, notice }
    public enum Resolution: Equatable { case pending, allowed, denied(String?), automatic }

    public nonisolated let id = UUID()
    public let kind: Kind
    public internal(set) var text: String
    public internal(set) var toolCallId: String?
    public internal(set) var toolKind: String?
    public internal(set) var status: String?
    /// For a failed tool: what it reported.
    public internal(set) var detail: String?
    public internal(set) var options: [PermissionOption] = []
    /// For approvals: the action asked about, with its raw input.
    public internal(set) var call: ToolCallInfo?
    public internal(set) var resolution: Resolution = .automatic

    init(_ kind: Kind, text: String = "") {
        self.kind = kind
        self.text = text
    }
}

/// Turns a session into the voice front desk: no tools of its own, only the ones the app offers over MCP,
/// so it can talk and hand work off but never gets stuck doing the work.
public struct ConductorSetup: Sendable {
    public var systemPrompt: String
    /// An ACP MCP server entry (HTTP) that exposes the task tools.
    public var mcpServer: JSONValue
    public init(systemPrompt: String, mcpServer: JSONValue) {
        self.systemPrompt = systemPrompt
        self.mcpServer = mcpServer
    }
}

public struct AgentLaunchConfig: Sendable {
    public var ompURL: URL?
    public var helperURL: URL?
    public var workingDirectory: URL
    /// Environment for OMP itself, for example provider API keys.
    public var environment: [String: String]
    /// Environment for the Mac Assistant tool server.
    public var helperEnvironment: [String: String]
    public var preferredModel: String?
    /// What the assistant remembers about the user, added to its instructions.
    public var memoryDigest: String
    public var conductor: ConductorSetup?
    /// Whether browser/window perception activates for this session, and the default browser app when a tool omits one.
    public var perception: AgentPerceptionConfig = AgentPerceptionConfig()
    /// OMP settings for this app only, layered over the user's own configuration.
    public var settingsOverlay: URL?

    public init(ompURL: URL?, helperURL: URL?, workingDirectory: URL, environment: [String: String] = [:], helperEnvironment: [String: String] = [:], preferredModel: String? = nil, memoryDigest: String = "", conductor: ConductorSetup? = nil, perception: AgentPerceptionConfig = AgentPerceptionConfig(), settingsOverlay: URL? = nil) {
        self.settingsOverlay = settingsOverlay
        self.conductor = conductor
        self.memoryDigest = memoryDigest
        self.ompURL = ompURL
        self.helperURL = helperURL
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.helperEnvironment = helperEnvironment
        self.preferredModel = preferredModel
        self.perception = perception
    }

    public static func locateOMP() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // The copy inside the app comes first: it is the version this build was tested with, and a new Mac has no other.
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/omp").path
        return [bundled, "\(home)/.local/bin/omp", "/opt/homebrew/bin/omp", "/usr/local/bin/omp", "\(home)/.bun/bin/omp"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }
}

/// A conversation with an Agent Client Protocol agent (OMP), with approval handled by an `ApprovalPolicy`.
@MainActor @Observable
public final class AgentSession {
    public enum ConnectionState: Equatable { case idle, starting, ready, failed(String) }

    public private(set) var entries: [AgentEntry] = []
    /// The same conversation as a tree of plan, steps, thoughts and subagents. `entries` stays for everything that reads it.
    public private(set) var trail = TrailBuilder()
    public private(set) var isBusy = false
    public private(set) var connectionState: ConnectionState = .idle
    public private(set) var models: [AgentModel] = []
    public private(set) var currentModel: String?
    public var policy: ApprovalPolicy { didSet { if policy != oldValue { needsRestart = true } } }
    /// Called when the agent waits on the user, so the app can bring itself forward.
    public var onNeedsAttention: ((AgentEntry) -> Void)?
    /// Called when an approval was answered, from anywhere (a button, a notification, voice).
    public var onPermissionResolved: ((AgentEntry) -> Void)?
    /// Everything notable the assistant does, for the activity log and notifications.
    public var onActivity: ((ActivityEvent) -> Void)?
    /// True while a scheduled routine runs with nobody watching. Only reading is allowed then, whatever the mode.
    public var isUnattended = false
    /// Called when a prompt has been answered, with the assistant's closing text for that turn.
    public var onTurnFinished: ((String) -> Void)?
    /// Called with each piece of the assistant's reply as it arrives, so it can be spoken before the reply ends.
    public var onAssistantText: ((String) -> Void)?
    /// Reports task-scoped browser/window events to the app's perception service. Never blocks the agent.
    public var onPerceptionSignal: ((PerceptionToolSignal) -> Void)?
    /// Which perception scope this session owns; set by TaskCenter to `task-<n>` before the session connects.
    public var perceptionScopeID: String = "chat"

    private struct TrackedPerceptionTool {
        var name: String?
        var title: String?
        var kind: String?
        var rawInput: JSONValue?
        var activation: PerceptionActivation?
        var objective: String
        var lastStatusEmitted: String?
    }
    private var perceptionTools: [String: TrackedPerceptionTool] = [:]
    private var perceptionConfig = AgentPerceptionConfig()

    private let configProvider: () -> AgentLaunchConfig
    private var connection: ACPConnection?
    private var sessionID: String?
    private var needsRestart = false
    private var eventTask: Task<Void, Never>?
    private var resolvers: [UUID: (PermissionOption?) -> Void] = [:]
    private var toolEntries: [String: AgentEntry] = [:]

    private enum Event: Sendable {
        case update(JSONValue)
        case permission(JSONValue, @Sendable (JSONValue) -> Void)
        case question(JSONValue, @Sendable (JSONValue) -> Void)
        case exited(String)
    }

    public init(policy: ApprovalPolicy, configProvider: @escaping () -> AgentLaunchConfig, perceptionScopeID: String = "chat") {
        self.policy = policy
        self.configProvider = configProvider
        self.perceptionScopeID = perceptionScopeID
    }

    // MARK: Conversation

    private var turnWaiters: [CheckedContinuation<String, Never>] = []

    /// Sends a message and waits for the assistant's closing words. This is how Shortcuts and Spotlight ask a question.
    /// If a turn is already running it waits for that one to finish first.
    public func askAndWait(_ text: String) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        while isBusy { try? await Task.sleep(nanoseconds: 300_000_000) }
        return await withCheckedContinuation { continuation in
            turnWaiters.append(continuation)
            send(trimmed)
        }
    }

    /// Prompts sent and not yet answered. More than one means the user redirected the assistant mid-task.
    private var promptsInFlight = 0

    /// With `steer`, a message sent while the assistant is working replaces the current work: the agent stops where it is
    /// and carries on from the new instruction, keeping everything it already learned.
    public func send(_ text: String, steer: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isBusy || steer else { return }
        let before = entries.count
        entries.append(AgentEntry(.user, text: Self.displayText(trimmed)))
        if isBusy { trail.endTurn(.cancelled) }
        trail.beginTurn(goal: Self.displayText(trimmed))
        onPerceptionSignal?(PerceptionToolSignal(kind: .refresh, taskID: perceptionScopeID,
                                                 objective: Self.displayText(trimmed)))
        isBusy = true
        promptsInFlight += 1
        Task {
            var outcome = TrailTurn.Outcome.finished
            var failure: String?
            do {
                try await ensureConnected()
                guard let connection, let sessionID else { throw ACPError(message: "Not connected.") }
                let result = try await connection.request("session/prompt", [
                    "sessionId": .string(sessionID),
                    "prompt": [["type": "text", "text": .string(trimmed)]],
                ])
                if result["stopReason"]?.string == "cancelled" { outcome = .cancelled }
            } catch {
                addNotice(error.localizedDescription)
                outcome = .failed
                failure = error.localizedDescription
            }
            promptsInFlight = max(0, promptsInFlight - 1)
            // A newer instruction replaced this prompt; its own completion closes the turn.
            if promptsInFlight > 0 { return }
            trail.endTurn(outcome, failure: failure)
            isBusy = false
            onPerceptionSignal?(PerceptionToolSignal(kind: .ended, taskID: perceptionScopeID,
                                                     objective: Self.perceptionObjective(from: trail)))
            perceptionTools.removeAll()
            let answer = entries.dropFirst(before).last { $0.kind == .assistant }?.text ?? ""
            let closing = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            onActivity?(ActivityEvent(kind: .finished, text: closing.isEmpty ? "Finished" : String(closing.prefix(240)), source: isUnattended ? "routine" : "chat"))
            onTurnFinished?(closing)
            let waiters = turnWaiters
            turnWaiters = []
            for waiter in waiters { waiter.resume(returning: closing) }
        }
    }

    /// Prompts from voice and routines carry a tag for the model; the transcript shows only what was said or scheduled.
    static func displayText(_ prompt: String) -> String {
        for tag in ["[voice] ", "[routine] ", "[task] ", "[event] "] where prompt.hasPrefix(tag) { return String(prompt.dropFirst(tag.count)) }
        return prompt
    }

    /// Fills the conversation from recorded agent updates, so the interface can be looked at without running the agent.
    /// With `leaveLastRunning`, the last turn stops partway and stays in progress.
    public func replayForPreview(_ turns: [(goal: String, updates: [JSONValue])], leaveLastRunning: Bool = false) {
        var clock = Date().addingTimeInterval(-300)
        for (index, turn) in turns.enumerated() {
            let isLast = index == turns.count - 1
            let updates = isLast && leaveLastRunning ? Array(turn.updates.prefix(turn.updates.count * 6 / 10)) : turn.updates
            entries.append(AgentEntry(.user, text: turn.goal))
            trail.beginTurn(goal: turn.goal, at: clock)
            for update in updates {
                clock = clock.addingTimeInterval(0.4)
                trail.apply(update, at: clock)
            }
            if !(isLast && leaveLastRunning) { trail.endTurn(at: clock) } else { isBusy = true }
            clock = clock.addingTimeInterval(20)
        }
    }

    /// Approvals waiting for an answer, oldest first.
    public var pendingApprovals: [AgentEntry] { entries.filter { $0.kind == .permission && $0.resolution == .pending } }

    /// What the assistant is doing right now, in a few words.
    public var activity: String { trail.current?.headline ?? "" }

    public func cancel() {
        onPerceptionSignal?(PerceptionToolSignal(kind: .cancelled, taskID: perceptionScopeID,
                                                 objective: Self.perceptionObjective(from: trail)))
        guard let connection, let sessionID else { return }
        for entry in entries where entry.kind == .permission && entry.resolution == .pending { settle(entry, with: nil) }
        Task { await connection.notify("session/cancel", ["sessionId": .string(sessionID)]) }
    }

    public func newChat() {
        onPerceptionSignal?(PerceptionToolSignal(kind: .ended, taskID: perceptionScopeID,
                                                 objective: Self.perceptionObjective(from: trail)))
        let old = connection
        connection = nil
        sessionID = nil
        eventTask?.cancel()
        entries.removeAll()
        trail = TrailBuilder()
        toolEntries.removeAll()
        perceptionTools.removeAll()
        resolvers.removeAll()
        isBusy = false
        promptsInFlight = 0
        connectionState = .idle
        Task { await old?.stop() }
    }

    public func setModel(_ id: String) {
        currentModel = id
        guard let connection, let sessionID else { return }
        Task {
            do {
                _ = try await connection.request("session/set_config_option", [
                    "sessionId": .string(sessionID), "configId": "model", "value": .string(id),
                ])
            } catch {
                addNotice("Could not switch model: \(error.localizedDescription)")
            }
        }
    }

    /// `option` is nil to cancel.
    public func answer(_ entry: AgentEntry, option: PermissionOption?) {
        guard entry.kind == .permission, entry.resolution == .pending else { return }
        if let option {
            entry.resolution = option.kind.hasPrefix("allow") ? .allowed : .denied(nil)
        } else {
            entry.resolution = .denied("Cancelled")
        }
        settle(entry, with: option)
        onPermissionResolved?(entry)
        onActivity?(ActivityEvent(kind: .approval, text: entry.text, detail: option == nil ? "Cancelled" : (entry.resolution == .allowed ? "Allowed" : "Denied"),
                                  ok: entry.resolution == .allowed))
    }

    /// Answers a pending approval by its id. This is how a notification button reaches the session.
    @discardableResult
    public func respond(toPermission id: UUID, allow: Bool) -> Bool {
        guard let entry = entries.first(where: { $0.id == id && $0.kind == .permission && $0.resolution == .pending }) else { return false }
        let kinds = allow ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"]
        guard let option = kinds.compactMap({ kind in entry.options.first { $0.kind == kind } }).first else { return false }
        answer(entry, option: option)
        return true
    }

    // MARK: Connection

    private func ensureConnected() async throws {
        if connection != nil, !needsRestart { return }
        if let old = connection {
            connection = nil
            await old.stop()
        }
        eventTask?.cancel()

        let config = configProvider()
        guard let omp = config.ompURL else {
            throw ACPError(message: "OMP was not found. Install it, or set its location in Settings.")
        }
        connectionState = .starting

        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        eventTask = Task { [weak self] in
            for await event in stream { await self?.handle(event) }
        }

        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraPath = [omp.deletingLastPathComponent().path, "\(home)/.local/bin", "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        environment["PATH"] = (extraPath + (environment["PATH"]?.split(separator: ":").map(String.init) ?? [])).joined(separator: ":")
        environment.merge(config.environment) { _, new in new }

        let helperAvailable = config.helperURL.map { FileManager.default.isExecutableFile(atPath: $0.path) } ?? false
        perceptionConfig = config.perception
        // No OMP plugins: one of them drives the Mac through a separate app, with its own macOS permissions and a second set of
        // tools for the same job. OMP's own `computer` and `browser` helpers run inside our process tree, so macOS sees one app.
        var arguments = ["acp", "--approval-mode", "write", "--no-session", "--no-extensions",
                         "--append-system-prompt", AgentPrompts.system(for: policy, helperAvailable: helperAvailable,
                                                                        memory: config.memoryDigest,
                                                                        perceptionEnabled: config.perception.enabled)]
        if let conductor = config.conductor {
            arguments = ["acp", "--approval-mode", "write", "--no-session", "--no-tools", "--thinking", "off", "--no-skills", "--no-rules",
                         "--no-context-files", "--no-extensions", "--no-title", "--no-lsp", "--system-prompt", conductor.systemPrompt]
        }
        if let model = config.preferredModel ?? currentModel { arguments += ["--model", model] }
        if let overlay = config.settingsOverlay, FileManager.default.fileExists(atPath: overlay.path) { arguments += ["--config", overlay.path] }

        let connection = ACPConnection(
            executable: omp, arguments: arguments, environment: environment, workingDirectory: config.workingDirectory,
            onNotification: { method, params in
                if method == "session/update", let update = params["update"] { continuation.yield(.update(update)) }
            },
            onRequest: { method, params in
                switch method {
                case "session/request_permission":
                    let response: JSONValue = await withCheckedContinuation { c in
                        continuation.yield(.permission(params) { c.resume(returning: $0) })
                    }
                    return .success(response)
                case "elicitation/create":
                    let response: JSONValue = await withCheckedContinuation { c in
                        continuation.yield(.question(params) { c.resume(returning: $0) })
                    }
                    return .success(response)
                default:
                    return .failure(ACPError(code: -32601, message: "Method not supported: \(method)"))
                }
            },
            onExit: { reason in
                continuation.yield(.exited(reason))
                continuation.finish()
            }
        )
        self.connection = connection
        needsRestart = false

        do {
            try await connection.start()
            _ = try await connection.request("initialize", [
                "protocolVersion": 1,
                "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false,
                                       "elicitation": ["form": [:]]],
            ])
            var servers: [JSONValue] = []
            if let conductor = config.conductor {
                servers.append(conductor.mcpServer)
            } else if helperAvailable, let helper = config.helperURL {
                var helperEnvironment = config.helperEnvironment
                if helperEnvironment["ASSISTANT_PERCEPTION_SCOPE"] == nil {
                    helperEnvironment["ASSISTANT_PERCEPTION_SCOPE"] = perceptionScopeID
                }
                servers.append([
                    "name": "mac-assistant", "command": .string(helper.path), "args": [],
                    "env": .array(helperEnvironment.sorted { $0.key < $1.key }.map { ["name": .string($0.key), "value": .string($0.value)] }),
                ])
            }
            let created = try await connection.request("session/new", [
                "cwd": .string(config.workingDirectory.path), "mcpServers": .array(servers),
            ])
            sessionID = created["sessionId"]?.string
            readModels(from: created["configOptions"])
            connectionState = .ready
        } catch {
            self.connection = nil
            await connection.stop()
            connectionState = .failed(error.localizedDescription)
            throw error
        }
    }

    private func readModels(from options: JSONValue?) {
        guard let model = options?.array?.first(where: { $0["id"]?.string == "model" }) else { return }
        models = (model["options"]?.array ?? []).compactMap { option in
            guard let id = option["value"]?.string else { return nil }
            return AgentModel(id: id, name: option["name"]?.string ?? id)
        }
        currentModel = model["currentValue"]?.string ?? currentModel
    }

    // MARK: Events

    private func handle(_ event: Event) {
        switch event {
        case .update(let update): handleUpdate(update)
        case .permission(let params, let resolve): handlePermission(params, resolve)
        case .question(let params, let resolve):
            switch AgentQuestion(params) {
            case .approval(let call, let options): decide(call, options: options) { resolve(AgentQuestion.reply($0)) }
            case .other(let reply): resolve(reply)
            }
        case .exited(let reason):
            connection = nil
            if isBusy || connectionState == .ready {
                addNotice(reason.isEmpty ? "The assistant stopped." : reason)
            }
            connectionState = .idle
        }
    }

    private func handleUpdate(_ update: JSONValue) {
        trail.apply(update)
        switch update["sessionUpdate"]?.string {
        case "agent_message_chunk":
            guard let chunk = update["content"]?["text"]?.string else { return }
            onAssistantText?(chunk)
            if let last = entries.last, last.kind == .assistant {
                last.text += chunk
            } else {
                entries.append(AgentEntry(.assistant, text: chunk))
            }
        case "tool_call":
            let entry = AgentEntry(.tool, text: update["title"]?.string ?? "Working…")
            entry.toolCallId = update["toolCallId"]?.string
            entry.toolKind = update["kind"]?.string
            entry.status = update["status"]?.string
            entries.append(entry)
            if let id = entry.toolCallId {
                toolEntries[id] = entry
                trackPerceptionTool(id: id, name: update["name"]?.string, title: update["title"]?.string,
                                    kind: update["kind"]?.string, rawInput: update["rawInput"],
                                    status: update["status"]?.string)
            }
        case "tool_call_update":
            guard let id = update["toolCallId"]?.string, let entry = toolEntries[id] else { return }
            trackPerceptionTool(id: id, name: update["name"]?.string, title: update["title"]?.string,
                                kind: update["kind"]?.string, rawInput: update["rawInput"],
                                status: update["status"]?.string)
            let previous = entry.status
            if let status = update["status"]?.string { entry.status = status }
            if entry.status == "failed", let text = update["rawOutput"]?["content"]?[0]?["text"]?.string {
                let line = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty && !$0.hasPrefix("[exit code") }
                entry.detail = line.map { String($0.prefix(240)) }
            }
            if let title = update["title"]?.string, !title.isEmpty { entry.text = title }
            if previous != entry.status, entry.status == "completed" || entry.status == "failed",
               !["read", "search", "think"].contains(entry.toolKind ?? "") {
                onActivity?(ActivityEvent(kind: .action, text: entry.text, detail: entry.detail, ok: entry.status == "completed", source: isUnattended ? "routine" : "chat"))
            }
        case "config_option_update":
            readModels(from: update["configOptions"])
        default:
            break
        }
    }

    private static func perceptionObjective(from trail: TrailBuilder) -> String {
        let goal = trail.current?.goal.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return goal.isEmpty ? "Observe and operate the current window" : goal
    }

    /// Tracks browser/window tool calls and reports scoped start/refresh/completion events.
    /// It never blocks the agent and never sends an unsolicited prompt/steer to the model.
    private func trackPerceptionTool(id: String, name: String?, title: String?, kind: String?,
                                     rawInput: JSONValue?, status: String?) {
        guard perceptionConfig.enabled else { return }
        var tracked = perceptionTools[id] ?? TrackedPerceptionTool(objective: Self.perceptionObjective(from: trail))
        if let name, !name.isEmpty { tracked.name = name }
        if let title, !title.isEmpty { tracked.title = title }
        if let kind, !kind.isEmpty { tracked.kind = kind }
        if let rawInput { tracked.rawInput = rawInput }

        let hadActivation = tracked.activation != nil
        if tracked.activation == nil,
           let activation = PerceptionActivationPolicy.detect(name: tracked.name, title: tracked.title, kind: tracked.kind,
                                                              rawInput: tracked.rawInput,
                                                              defaultBrowserApp: perceptionConfig.defaultBrowserApp) {
            tracked.activation = activation
            tracked.objective = Self.perceptionObjective(from: trail)
            perceptionTools[id] = tracked
            onPerceptionSignal?(PerceptionToolSignal(kind: .started, taskID: perceptionScopeID,
                                                     objective: tracked.objective, context: activation.context,
                                                     target: activation.target, toolName: tracked.name, title: tracked.title))
        } else if hadActivation, let activation = tracked.activation,
                  status == nil || status == "pending" || status == "in_progress" {
            tracked.objective = Self.perceptionObjective(from: trail)
            perceptionTools[id] = tracked
            onPerceptionSignal?(PerceptionToolSignal(kind: .refresh, taskID: perceptionScopeID,
                                                     objective: tracked.objective, context: tracked.title ?? activation.context,
                                                     target: activation.target, toolName: tracked.name, title: tracked.title))
        } else {
            perceptionTools[id] = tracked
        }

        guard let status, status == "completed" || status == "failed" else { return }
        if let activation = tracked.activation, tracked.lastStatusEmitted != status {
            tracked.lastStatusEmitted = status
            perceptionTools[id] = tracked
            onPerceptionSignal?(PerceptionToolSignal(kind: .completed, taskID: perceptionScopeID,
                                                     objective: tracked.objective, context: tracked.title ?? activation.context,
                                                     target: activation.target, toolName: tracked.name, title: tracked.title))
        } else if tracked.activation == nil,
                  PerceptionActivationPolicy.isLiveViewTool(name: tracked.name, title: tracked.title),
                  tracked.lastStatusEmitted != status {
            tracked.lastStatusEmitted = status
            perceptionTools[id] = tracked
            onPerceptionSignal?(PerceptionToolSignal(kind: .refresh, taskID: perceptionScopeID,
                                                     objective: tracked.objective, context: tracked.title,
                                                     toolName: tracked.name, title: tracked.title))
        }
    }

    private func handlePermission(_ params: JSONValue, _ resolve: @escaping @Sendable (JSONValue) -> Void) {
        let tool = params["toolCall"] ?? .null
        let options = (params["options"]?.array ?? []).compactMap { o -> PermissionOption? in
            guard let id = o["optionId"]?.string, let kind = o["kind"]?.string else { return nil }
            return PermissionOption(id: id, name: o["name"]?.string ?? id, kind: kind)
        }
        let call = ToolCallInfo(
            id: tool["toolCallId"]?.string ?? UUID().uuidString,
            title: tool["title"]?.string ?? "Action",
            kind: tool["kind"]?.string ?? "other",
            rawInput: tool["rawInput"],
            locations: (tool["locations"]?.array ?? []).compactMap { $0["path"]?.string }
        )
        decide(call, options: options) { option in
            resolve(option.map { ["outcome": ["outcome": "selected", "optionId": .string($0.id)]] } ?? ["outcome": ["outcome": "cancelled"]])
        }
    }

    /// Applies the user's rules to an approval, however the agent asked for it. `reply` gets nil when the approval is cancelled.
    private func decide(_ call: ToolCallInfo, options: [PermissionOption], reply: @escaping (PermissionOption?) -> Void) {
        func pick(_ kinds: [String]) -> PermissionOption? { kinds.compactMap { k in options.first { $0.kind == k } }.first }

        if isUnattended {
            if ApprovalPolicy.allowedUnattended(call) {
                reply(pick(["allow_once", "allow_always"]))
            } else {
                entries.append(AgentEntry(.notice, text: "Blocked while you were away: \(call.title). Routines can read and notify, nothing more."))
                onActivity?(ActivityEvent(kind: .blocked, text: call.title, detail: "Routines can only read and notify", ok: false, source: "routine"))
                reply(pick(["reject_once", "reject_always"]))
            }
            return
        }
        switch policy.decide(call) {
        case .allow:
            reply(pick(["allow_once", "allow_always"]))
        case .deny(let reason):
            let notice = AgentEntry(.notice, text: "Blocked: \(call.title). \(reason)")
            entries.append(notice)
            onActivity?(ActivityEvent(kind: .blocked, text: call.title, detail: reason, ok: false))
            reply(pick(["reject_once", "reject_always"]))
        case .ask(let reason):
            let entry = AgentEntry(.permission, text: call.title)
            entry.toolKind = call.kind
            entry.call = call
            entry.options = options
            entry.resolution = .pending
            if let reason { entry.status = reason }
            entries.append(entry)
            resolvers[entry.id] = reply
            onNeedsAttention?(entry)
        }
    }

    private func settle(_ entry: AgentEntry, with option: PermissionOption?) {
        guard let resolve = resolvers.removeValue(forKey: entry.id) else { return }
        resolve(option)
    }

    private func addNotice(_ text: String) {
        entries.append(AgentEntry(.notice, text: text))
    }
}
