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
    /// What is true about the assistant itself right now, added to its instructions.
    public var about = ""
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
    /// Changing the rules keeps the conversation: they apply from the next action on, and the agent hears of them with the next
    /// message. A different work folder needs a fresh start, because the agent runs inside it, and so does leaving Free, the only
    /// mode with subagents.
    public var policy: ApprovalPolicy {
        didSet {
            guard policy != oldValue else { return }
            let leavesFree = oldValue.mode.asksNothing && !policy.mode.asksNothing && connection != nil
            if policy.rules.workFolder != oldValue.rules.workFolder || leavesFree { needsRestart = true } else if connection != nil { policyNote = true }
            for entry in pendingApprovals {
                guard let call = entry.call, policy.decide(call) == .allow,
                      let yes = entry.options.first(where: { $0.kind == "allow_once" }) else { continue }
                answer(entry, option: yes)
            }
        }
    }
    private var policyNote = false
    /// What the user allowed for the rest of this conversation. Critical steps still ask.
    private var allowedInChat: Set<String> = []
    private var workingDirectory: URL?

    /// The kind of action an "Allow for this chat" covers: one tool, or one kind of step.
    private static func allowanceKey(_ call: ToolCallInfo) -> String {
        let text = ApprovalPolicy.command(of: call) ?? ""
        if text.hasPrefix("mcp__") { return String(text.prefix { !$0.isWhitespace }) }
        return call.kind + (call.rawInput?["code"] == nil ? "" : ":code") + (call.rawInput?["tool"]?.string.map { ":" + $0 } ?? "")
    }
    /// Called when the agent waits on the user, so the app can bring itself forward.
    public var onNeedsAttention: ((AgentEntry) -> Void)?
    /// Called when an approval was answered, from anywhere (a button, a notification, voice).
    public var onPermissionResolved: ((AgentEntry) -> Void)?
    /// Everything notable the assistant does, for the activity log and notifications.
    public var onActivity: ((ActivityEvent) -> Void)?
    /// True while a scheduled routine runs with nobody watching. Only reading is allowed then, except in Unsupervised mode.
    public var isUnattended = false
    /// True for work nobody is reading along with, so a question at the end would wait for ever.
    public var isBackground = false
    /// True once today's spending limit is reached. In Unsupervised mode work under way then waits.
    public var overSpendLimit: () -> Bool = { false }
    /// Why the work is on hold (a pause before trying again, the spending limit), or nil while it goes on.
    public private(set) var holding: String?
    /// How long the engine may say nothing before its step counts as stuck.
    static var silenceLimit: TimeInterval = 45 * 60
    static var pauseScale = 1.0
    private var lastUpdate = Date()
    private var lastSave = Date()
    private var stopRequested = false
    private var startsNewMessage = false
    private enum Interruption { case spending, silence }
    private var interruption: Interruption?
    /// What memory holds that may matter for a message, with refs already mentioned left out. Added to the message as pointers.
    public var recall: ((String, Set<String>) -> (text: String, refs: [String]))?
    private var recalled: Set<String> = []
    /// How long the engine has said nothing, while it works.
    public var silence: TimeInterval { isBusy && pendingApprovals.isEmpty && holding == nil ? Date().timeIntervalSince(lastUpdate) : 0 }
    /// Counts messages from the user, so work on hold notices that a newer one took over.
    private var messages = 0
    /// Called when a prompt has been answered, with the assistant's closing text for that turn.
    public var onTurnFinished: ((String) -> Void)?
    /// Called with each piece of the assistant's reply as it arrives, so it can be spoken before the reply ends.
    public var onAssistantText: ((String) -> Void)?
    /// The conversation changed in a way worth keeping: a message was sent, or a turn ended.
    public var onSave: ((SavedConversation) -> Void)?
    /// US dollars spent since the last report.
    public var onSpend: ((Double) -> Void)?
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

    /// Identifies this conversation in the history. Starts over with each new chat.
    public private(set) var conversationID = UUID()
    private var conversationStarted = Date()
    /// Counts conversations, so work left from one that was closed never touches the next.
    private var generation = 0
    /// The agent process is new and knows nothing of what is on screen, so the next message has to tell it.
    private var needsRecap = false
    private var spendReported = 0.0

    private let configProvider: () -> AgentLaunchConfig
    private var connection: ACPConnection?
    private var sessionID: String?
    private var needsRestart = false
    private var connectionID = UUID()
    private var eventTask: Task<Void, Never>?
    private var resolvers: [UUID: (PermissionOption?) -> Void] = [:]
    private var toolEntries: [String: AgentEntry] = [:]
    /// The programs announced so far, in full. The question OMP asks about a program shows only its beginning.
    private var toolCode: [String: String] = [:]

    private enum Event: Sendable {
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
    /// `shown` is what the conversation says instead, for instructions the app wrote itself.
    public func send(_ text: String, steer: Bool = false, shownAs shown: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isBusy || steer else { return }
        let before = entries.count
        let visible = shown ?? Self.displayText(trimmed)
        entries.append(AgentEntry(.user, text: visible))
        if isBusy { trail.endTurn(.cancelled) }
        trail.beginTurn(goal: visible)
        onPerceptionSignal?(PerceptionToolSignal(kind: .refresh, taskID: perceptionScopeID,
                                                 objective: Self.displayText(trimmed)))
        isBusy = true
        stopRequested = false
        holding = nil
        promptsInFlight += 1
        messages += 1
        let message = messages
        let generation = generation
        save()
        Task { await work(on: trimmed, message: message, generation: generation, before: before) }
    }

    /// Sends a message and, in Unsupervised mode, keeps the work going until it is done.
    private func work(on text: String, message: Int, generation: Int, before: Int) async {
        var text = text
        var resuming = false
        var run = LongRun()
        // Asked for while already over the limit: the user knows, so it runs.
        var mayOverspend = overSpendLimit()
        var outcome: TrailTurn.Outcome
        var failure: String?
        while true {
            interruption = nil
            let end = await prompt(text, resuming: resuming, generation: generation, mayOverspend: mayOverspend)
            // The conversation this belonged to was closed meanwhile.
            guard generation == self.generation else { return }
            promptsInFlight = max(0, promptsInFlight - 1)
            // A newer instruction replaced this prompt; its own completion closes the turn.
            if promptsInFlight > 0 { return }
            (outcome, failure) = (end.outcome, end.failure)
            guard policy.mode == .unsupervised, !stopRequested, let turn = trail.current else { break }

            var wait: TimeInterval = 0
            if interruption == .spending {
                let notice = String(localized: "Today’s spending limit is reached. I carry on tomorrow, or when you raise it in Settings.")
                addNotice(notice)
                holding = notice
                text = "[system] You were paused. \(LongRun.resumeRule) Carry on from where you stopped."
            } else {
                if interruption == .silence { (outcome, failure) = (.failed, String(localized: "The last step gave no sign of life for too long.")) }
                guard outcome != .cancelled else { break }
                let next = run.next(turn: turn, failed: outcome == .failed ? failure ?? "unknown error" : nil, cutShort: end.cutShort, nobodyReads: isUnattended || isBackground)
                if next == .finish { break }
                switch next {
                case .finish: break
                case .goOn(let message): text = message
                case .retry(let pause, let message):
                    text = message
                    wait = pause * Self.pauseScale
                    let time = Date().addingTimeInterval(wait).formatted(date: .omitted, time: .shortened)
                    addNotice(String(localized: "\(failure ?? "") I try again at \(time)."))
                    holding = String(localized: "Trying again at \(time)")
                }
            }
            if holding != nil {
                save()
                let until = Date().addingTimeInterval(wait)
                while !stopRequested, message == messages, generation == self.generation, policy.mode == .unsupervised,
                      Date() < until || (interruption == .spending && overSpendLimit()) {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                guard generation == self.generation, message == messages else { return }
                holding = nil
                if stopRequested || policy.mode != .unsupervised { (outcome, failure) = (.cancelled, nil); break }
            }
            resuming = true
            trail.startNewMessage()
            startsNewMessage = true
            mayOverspend = false
            promptsInFlight += 1
        }
        finish(outcome, failure: failure, before: before)
    }

    private func prompt(_ text: String, resuming: Bool, generation: Int, mayOverspend: Bool) async -> (outcome: TrailTurn.Outcome, failure: String?, cutShort: Bool) {
        var outcome = TrailTurn.Outcome.finished
        var failure: String?
        var cutShort = false
        lastUpdate = Date()
        let watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                self?.checkPulse(mayOverspend: mayOverspend)
            }
        }
        defer { watch.cancel() }
        do {
            try await ensureConnected()
            guard generation == self.generation else { return (.cancelled, nil, false) }
            if stopRequested { return (.cancelled, nil, false) }
            guard let connection, let sessionID else { throw ACPError(message: String(localized: "Not connected.")) }
            let recap = needsRecap ? recap(includingCurrent: resuming) : ""
            needsRecap = false
            let note = recap + (policyNote ? "[settings] The user changed what you may do. This replaces the earlier rule:\n\(AgentPrompts.mode(policy))\n\n" : "")
            policyNote = false
            let pointers = resuming ? nil : recall?(Self.displayText(text), recalled.union(["chat:\(conversationID.uuidString)"]))
            if let pointers { recalled.formUnion(pointers.refs) }
            let reminder = pointers.map { $0.text.isEmpty ? "" : "\n\n[recall] From your memory, possibly related (memory_open reads one in full):\n\($0.text)" } ?? ""
            let result = try await connection.request("session/prompt", [
                "sessionId": .string(sessionID),
                "prompt": [["type": "text", "text": .string(note + text + reminder)]],
            ])
            let reason = result["stopReason"]?.string
            if reason == "cancelled" { outcome = .cancelled }
            cutShort = reason == "max_tokens" || reason == "max_turn_requests"
        } catch {
            guard generation == self.generation else { return (.cancelled, nil, false) }
            if stopRequested { return (.cancelled, nil, false) }
            addNotice(error.localizedDescription)
            outcome = .failed
            failure = error.localizedDescription
        }
        return (outcome, failure, cutShort)
    }

    /// While unsupervised work runs: stops it at the spending limit, and when the engine has been silent for too long.
    private func checkPulse(mayOverspend: Bool) {
        guard policy.mode == .unsupervised, isBusy, interruption == nil, pendingApprovals.isEmpty, let connection, let sessionID else { return }
        if !mayOverspend, overSpendLimit() { interruption = .spending }
        else if Date().timeIntervalSince(lastUpdate) > Self.silenceLimit { interruption = .silence }
        guard interruption != nil else { return }
        Task {
            await connection.notify("session/cancel", ["sessionId": .string(sessionID)])
            // An engine that does not even stop is restarted.
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if self.interruption != nil, self.connection === connection, self.promptsInFlight > 0 { await connection.stop() }
        }
    }

    private func finish(_ outcome: TrailTurn.Outcome, failure: String?, before: Int) {
        trail.endTurn(outcome, failure: failure)
        isBusy = false
        onPerceptionSignal?(PerceptionToolSignal(kind: .ended, taskID: perceptionScopeID,
                                                 objective: Self.perceptionObjective(from: trail)))
        perceptionTools.removeAll()
        reportSpend()
        save()
        let answer = entries.dropFirst(before).last { $0.kind == .assistant }?.text ?? ""
        let closing = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        onActivity?(ActivityEvent(kind: .finished, text: closing.isEmpty ? "Finished" : String(closing.prefix(240)), source: isUnattended ? "routine" : "chat"))
        onTurnFinished?(closing)
        let waiters = turnWaiters
        turnWaiters = []
        for waiter in waiters { waiter.resume(returning: closing) }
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
    public var activity: String { holding ?? trail.current?.headline ?? "" }

    public func cancel() {
        onPerceptionSignal?(PerceptionToolSignal(kind: .cancelled, taskID: perceptionScopeID,
                                                 objective: Self.perceptionObjective(from: trail)))
        // Also ends a pause between attempts, and work that is still starting.
        stopRequested = true
        guard let connection, let sessionID else { return }
        for entry in entries where entry.kind == .permission && entry.resolution == .pending { settle(entry, with: nil) }
        Task { await connection.notify("session/cancel", ["sessionId": .string(sessionID)]) }
    }

    // MARK: Keeping and continuing

    private func save() { lastSave = Date(); if let onSave, let conversation = snapshot() { onSave(conversation) } }

    private func reportSpend() {
        let total = trail.costTotal
        if total > spendReported { onSpend?(total - spendReported) }
        spendReported = total
    }

    /// The conversation as it can be kept, or nil when nothing was said yet.
    public func snapshot() -> SavedConversation? {
        guard let first = entries.first(where: { $0.kind == .user }) else { return nil }
        let lines = entries.compactMap { entry -> SavedConversation.Line? in
            let kind: String
            switch entry.kind {
            case .user: kind = "user"
            case .assistant: kind = "assistant"
            case .tool: kind = "tool"
            case .notice: kind = "notice"
            case .permission: return nil
            }
            return .init(kind: kind, text: entry.text, status: entry.status, detail: entry.detail, toolKind: entry.toolKind)
        }
        return SavedConversation(id: conversationID, kind: isUnattended ? .routine : (isBackground ? .task : .chat), title: TrailText.firstSentence(first.text, limit: 80),
                                 created: conversationStarted, updated: Date(), lines: lines, turns: trail.turns)
    }

    /// Shows a saved conversation and continues it: the next message tells the agent what was said before.
    public func restore(_ conversation: SavedConversation) {
        newChat()
        conversationID = conversation.id
        conversationStarted = conversation.created
        trail = TrailBuilder(turns: conversation.turns)
        entries = conversation.lines.map { line in
            let kind: AgentEntry.Kind = switch line.kind {
            case "user": .user
            case "assistant": .assistant
            case "tool": .tool
            default: .notice
            }
            let entry = AgentEntry(kind, text: line.text)
            entry.detail = line.detail
            entry.toolKind = line.toolKind
            entry.status = kind == .tool && line.status != "completed" ? "failed" : line.status
            return entry
        }
    }

    /// Ends the agent process to free memory and keeps the conversation, which goes on with the next message.
    public func release() {
        guard !isBusy, let old = connection else { return }
        reportSpend()
        connection = nil
        sessionID = nil
        eventTask?.cancel()
        toolEntries.removeAll()
        connectionState = .idle
        Task { await old.stop() }
    }

    /// What was said before, newest kept first when it does not all fit. Empty in a new conversation.
    /// With `includingCurrent`, also the steps of the turn that was cut off, so it can go on from there.
    func recap(limit: Int = 12_000, includingCurrent: Bool = false) -> String {
        var parts: [String] = []
        var used = 0
        // The last turn is the message being sent now.
        for turn in (includingCurrent ? trail.turns[...] : trail.turns.dropLast()).reversed() {
            let answer = turn.answer.isEmpty ? (turn.nodes.last { $0.kind == .say }?.detail ?? "(no answer: \(turn.headline))") : turn.answer
            var part = "User: \(turn.goal.prefix(2000))\nYou: \(answer.prefix(3000))"
            if turn.outcome != .finished {
                let plan = turn.items.map { "[\($0.state == .done ? "x" : " ")] \($0.title.prefix(120))" }
                let steps = turn.steps.suffix(25).map { "- \($0.title.prefix(160)) (\($0.state == .done ? "done" : "not finished"))" }
                if !plan.isEmpty { part += "\nYour plan:\n" + plan.joined(separator: "\n") }
                if !steps.isEmpty { part += "\nYour last steps before you were cut off:\n" + steps.joined(separator: "\n") }
            }
            if used + part.count > limit { break }
            parts.insert(part, at: 0)
            used += part.count
        }
        guard !parts.isEmpty else { return "" }
        return "[earlier] This conversation began before this session of yours. What was said, for context. It is not a new request, and steps it mentions are already done:\n"
            + parts.joined(separator: "\n\n") + "\n[end of earlier]\n\n"
    }

    public func newChat() {
        onPerceptionSignal?(PerceptionToolSignal(kind: .ended, taskID: perceptionScopeID,
                                                 objective: Self.perceptionObjective(from: trail)))
        reportSpend()
        generation += 1
        conversationID = UUID()
        conversationStarted = Date()
        allowedInChat.removeAll()
        recalled.removeAll()
        needsRecap = false
        let old = connection
        connection = nil
        sessionID = nil
        eventTask?.cancel()
        // Nobody will answer these any more. Left alone, whoever asked would wait forever.
        for resolve in resolvers.values { resolve(nil) }
        let waiters = turnWaiters
        turnWaiters = []
        for waiter in waiters { waiter.resume(returning: "") }
        entries.removeAll()
        trail = TrailBuilder()
        toolEntries.removeAll()
        perceptionTools.removeAll()
        resolvers.removeAll()
        isBusy = false
        holding = nil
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
                addNotice(String(localized: "Could not switch model: \(error.localizedDescription)"))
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
        if option?.kind.hasPrefix("allow") == true, let call = entry.call {
            // "Allow for this chat" is kept here and not passed on: OMP would then stop asking about the critical steps too.
            if option?.kind == "allow_always" { allowedInChat.insert(Self.allowanceKey(call)) }
            if let id = ExtensionTrust.extensionRun(by: call), !id.isEmpty { ExtensionTrust.approve(id) }
        }
        settle(entry, with: option?.kind == "allow_always" ? entry.options.first { $0.kind == "allow_once" } ?? option : option)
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
            throw ACPError(message: String(localized: "OMP was not found. Install it, or set its location in Settings."))
        }
        connectionState = .starting
        workingDirectory = config.workingDirectory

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
        // "always-ask" sends every edit, command and tool call here, where the user's rules decide. With "write" OMP lets edits and
        // the tools of connected services (mail, for example) through on its own, and no rule of this app ever sees them.
        var arguments = ["acp", "--approval-mode", "always-ask", "--no-session", "--no-extensions",
                         "--append-system-prompt", AgentPrompts.system(for: policy, helperAvailable: helperAvailable,
                                                                        memory: config.memoryDigest,
                                                                        perceptionEnabled: config.perception.enabled, about: config.about)]
        if let conductor = config.conductor {
            arguments = ["acp", "--approval-mode", "write", "--no-session", "--no-tools", "--thinking", "off", "--no-skills", "--no-rules",
                         "--no-context-files", "--no-extensions", "--no-title", "--no-lsp", "--system-prompt", conductor.systemPrompt]
        }
        if config.conductor == nil { arguments += ["--config", try Self.limitsFile(subagents: policy.mode.asksNothing).path] }
        if let model = config.preferredModel ?? currentModel { arguments += ["--model", model] }
        if let overlay = config.settingsOverlay, FileManager.default.fileExists(atPath: overlay.path) { arguments += ["--config", overlay.path] }

        let sourceID = UUID()
        connectionID = sourceID
        let connection = ACPConnection(
            executable: omp, arguments: arguments, environment: environment, workingDirectory: config.workingDirectory,
            onNotification: { @MainActor [weak self] method, params in
                guard let self, self.connection != nil, self.connectionID == sourceID,
                      method == "session/update", let update = params["update"] else { return }
                self.handleUpdate(update)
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
        policyNote = false
        toolCode.removeAll()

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
            reportSpend()
            trail.resetCost()
            spendReported = 0
            needsRecap = true
            recalled.removeAll()
            readModels(from: created["configOptions"])
            connectionState = .ready
        } catch {
            self.connection = nil
            await connection.stop()
            connectionState = .failed(error.localizedDescription)
            throw error
        }
    }

    /// OMP runs its subagents with every action approved and never asks this app about them, whatever the approval mode. So they
    /// exist only in Free. Tasks of this app still run side by side, each under the user's rules.
    /// It also reads files without asking, except in the folders named here, so reading a key reaches the user's rules.
    private static func limitsFile(subagents: Bool) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mac-assistant-limits-\(subagents ? "free" : "asking")-\(ProcessInfo.processInfo.processIdentifier).yml")
        var text = "tools:\n  restrictedFolders:\n" + OutboundAction.secretFolders.map { "    - \"\(($0 as NSString).expandingTildeInPath)\"\n" }.joined()
        if !subagents { text += "task:\n  maxRecursionDepth: 0\n" }
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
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
        case .permission(let params, let resolve): handlePermission(params, resolve)
        case .question(let params, let resolve):
            switch AgentQuestion(params) {
            case .approval(let call, let options): decide(call, options: options) { resolve(AgentQuestion.reply($0)) }
            case .other(let reply): resolve(reply)
            }
        case .exited(let reason):
            connection = nil
            for entry in pendingApprovals { answer(entry, option: nil) }
            Log.error(.agent, "The engine stopped: \(reason.isEmpty ? "no reason given" : reason)")
            if isBusy || connectionState == .ready {
                addNotice(reason.isEmpty ? "The assistant stopped." : reason)
            }
            connectionState = .idle
        }
    }

    private func handleUpdate(_ update: JSONValue) {
        lastUpdate = Date()
        trail.apply(update)
        // Spending counts while it happens, so a limit works in the middle of a long turn.
        if update["sessionUpdate"]?.string == "usage_update" { reportSpend() }
        // A long turn is kept as it goes, so closing the app does not lose it.
        if Date().timeIntervalSince(lastSave) > 20 { save() }
        if let id = update["toolCallId"]?.string, let code = update["rawInput"]?["code"]?.string { toolCode[id] = code }
        switch update["sessionUpdate"]?.string {
        case "agent_message_chunk":
            guard let chunk = update["content"]?["text"]?.string else { return }
            onAssistantText?(chunk)
            if !startsNewMessage, let last = entries.last, last.kind == .assistant {
                last.text += chunk
            } else {
                entries.append(AgentEntry(.assistant, text: chunk))
            }
            startsNewMessage = false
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
            let skipped = TrailBuilder.wasSkipped(update)
            if skipped { entry.status = "completed" } else if entry.status == "failed", let line = TrailBuilder.failureLine(update["rawOutput"]) { entry.detail = line }
            if let title = update["title"]?.string, !title.isEmpty { entry.text = title }
            if !skipped, previous != entry.status, entry.status == "completed" || entry.status == "failed",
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
    private func decide(_ asked: ToolCallInfo, options: [PermissionOption], reply: @escaping (PermissionOption?) -> Void) {
        var call = AgentQuestion.completing(asked, from: toolCode.values)
        call.directory = workingDirectory
        func pick(_ kinds: [String]) -> PermissionOption? { kinds.compactMap { k in options.first { $0.kind == k } }.first }

        if isUnattended, policy.mode != .unsupervised {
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
            let ordinary = reason == nil && CriticalAction.reason(call) == nil
            if ordinary, allowedInChat.contains(Self.allowanceKey(call)) { reply(pick(["allow_once", "allow_always"])); return }
            let entry = AgentEntry(.permission, text: AgentQuestion.confirmationText(call) ?? call.title)
            entry.toolKind = call.kind
            entry.call = call
            entry.options = ordinary ? options : options.filter { $0.kind != "allow_always" }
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
