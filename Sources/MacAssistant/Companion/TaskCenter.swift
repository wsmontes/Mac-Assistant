import AppKit
import AssistantCore
import NaturalLanguage

/// One thing the assistant is working on in the background. Each task is its own agent session, so tasks run side by side
/// and any of them can be redirected without waiting for the others.
@MainActor @Observable
final class VoiceTask: Identifiable {
    nonisolated let number: Int
    let title: String
    let session: AgentSession
    private(set) var startedAt = Date()
    private(set) var finishedAt: Date?
    private(set) var result = ""
    private(set) var isQueued = false
    private(set) var restoredState: String?
    private(set) var failureText: String?
    /// What to say when it starts again, instead of its original instructions.
    var nextInstruction: String?
    /// Asked for out loud, so the news about it is spoken too.
    var byVoice = false
    var conversation: UUID?
    var deferStart = false
    var lastSpokenProgress = Date()
    var stoppedByUser = false
    /// Set by TaskCenter so stopping a queued task also updates persistence and pumps the queue.
    var onStop: (() -> Void)?
    /// The user closed this task's bubble.
    var dismissed = false
    /// Which other agent asked for this task ("codex", "claude"), or nil when the user did.
    var origin: String?
    var displayTitle: String { origin.map { "\($0.capitalized) · \(title)" } ?? title }
    nonisolated var id: Int { number }
    var isRunning: Bool { session.isBusy || isChecking }
    /// A second model is looking at the finished work.
    var isChecking = false
    /// It was sent back once already, so this time its answer stands.
    var wasSentBack = false

    init(number: Int, title: String, session: AgentSession) {
        self.number = number
        self.title = title
        self.session = session
    }

    func markFinished(result: String) { finishedAt = Date(); self.result = result; isQueued = false; restoredState = nil; failureText = nil }
    func markQueued() { isQueued = true; finishedAt = nil; restoredState = nil; failureText = nil; result = "" }
    func markStopped() { stoppedByUser = true; finishedAt = Date(); isQueued = false; restoredState = "stopped" }
    func markRestored(_ record: TaskRecord) {
        result = record.result
        startedAt = record.startedAt ?? record.createdAt
        conversation = record.conversation
        origin = record.origin
        failureText = record.error
        isQueued = record.state == .queued
        switch record.state {
        case .queued: restoredState = nil
        case .interrupted: restoredState = "interrupted"; finishedAt = record.finishedAt ?? Date()
        case .failed: restoredState = "failed"; stoppedByUser = false; finishedAt = record.finishedAt ?? record.createdAt
        case .stopped: restoredState = "stopped"; stoppedByUser = true; finishedAt = record.finishedAt ?? record.createdAt
        case .finished: restoredState = "finished"; stoppedByUser = false; finishedAt = record.finishedAt ?? record.createdAt
        default: restoredState = nil
        }
    }
    func markRunning() {
        startedAt = Date()
        finishedAt = nil; stoppedByUser = false; isQueued = false; restoredState = nil; failureText = nil
        lastSpokenProgress = Date()
    }

    func stop() {
        if let onStop { onStop(); return }
        stoppedByUser = true
        session.cancel()
    }

    /// It stopped before its work was done, so it can go on.
    var canContinue: Bool { ["interrupted", "failed", "stopped"].contains(state) }
    var isActive: Bool { isRunning || isQueued }

    /// How far along, from the plan the task wrote for itself, or from its steps.
    var progress: (done: Int, total: Int)? { session.trail.current?.progress }

    /// What the task is doing now, in plain words, for its bubble.
    var line: String {
        switch state {
        case "waiting_for_approval": return String(localized: "Waiting for your approval")
        case "running":
            if isChecking { return String(localized: "Checking the result…") }
            if let holding = session.holding { return holding }
            guard let turn = session.trail.current else { return String(localized: "Starting…") }
            if let step = turn.steps.last(where: { $0.state == .running }) {
                return step.title.hasPrefix("$") ? String(localized: "Running a command") : TrailLabel.step(step)
            }
            return turn.items.first(where: { $0.state == .running })?.title ?? String(localized: "Thinking…")
        case "finished": return result.isEmpty ? String(localized: "Done") : TrailText.firstSentence(Speaker.plain(result), limit: 160)
        case "failed": return failureText ?? session.trail.current?.failure ?? String(localized: "Something went wrong")
        case "interrupted": return String(localized: "Stopped when Mac Assistant closed")
        case "queued": return String(localized: "Waiting for a free slot")
        case "stopped": return String(localized: "Stopped")
        default: return ""
        }
    }

    var elapsedLabel: String {
        let seconds = max(0, Int((finishedAt ?? Date()).timeIntervalSince(startedAt)))
        if seconds >= 3600 { return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    var state: String {
        if isQueued { return "queued" }
        if session.pendingApprovals.first != nil { return "waiting_for_approval" }
        if isRunning { return "running" }
        if stoppedByUser { return "stopped" }
        if let restoredState { return restoredState }
        if session.trail.current?.outcome == .failed { return "failed" }
        return finishedAt == nil ? "idle" : "finished"
    }
}

/// The voice of the assistant and the desk that hands work out. The user talks to a conductor, an agent with no tools of its own
/// except the ones here: start a task, redirect it, stop it, ask how it is going. It never does the work, so it is always free to listen.
@MainActor @Observable
final class TaskCenter {
    static let maxRunning = 4
    /// How many tasks stay in the list. Their conversations stay in the history.
    private static let kept = 12
    /// A task that keeps being cut off is not started again by itself more often than this in a day.
    private static let maxResumes = 3

    private(set) var tasks: [VoiceTask] = []
    /// The most recently started or redirected task. A bare "stop" means this one.
    private(set) var focus: Int?
    /// The conversation with the user. Opens in the sidebar as "Voice".
    let conductor: AgentSession

    private let makeWorker: () -> AgentSession
    private let progressSeconds: () -> Int
    private let overSpendLimit: () -> Bool
    private let store: TaskStore?
    private let storageError: String?
    private let memory: MemoryStore
    private var server: ConductorServer
    private var serverReady: Task<Void, Never>
    private var events: [String] = []
    /// What was running when the app last closed.
    private var cutOff: [TaskRecord] = []
    private var spoken = ""

    /// Speaks a line. Set by the voice controller, which holds it until the user has finished talking.
    var announce: (String) -> Void = { _ in }
    var stopSpeaking: () -> Void = {}
    var endSession: () -> Void = {}
    var turnListeningOff: () -> Void = {}

    private final class Link: @unchecked Sendable { weak var center: TaskCenter? }

    init(makeWorker: @escaping () -> AgentSession, progressSeconds: @escaping () -> Int, conductorModel: @escaping () -> String,
         overSpendLimit: @escaping () -> Bool = { false }, store: TaskStore? = nil, memory: MemoryStore = MemoryStore()) {
        self.makeWorker = makeWorker
        self.progressSeconds = progressSeconds
        self.overSpendLimit = overSpendLimit
        let resolvedStore: TaskStore?
        let storageIssue: String?
        if let store {
            resolvedStore = store
            storageIssue = nil
        } else {
            do {
                resolvedStore = try TaskStore()
                storageIssue = nil
            } catch {
                resolvedStore = nil
                storageIssue = error.localizedDescription
            }
        }
        self.store = resolvedStore
        self.storageError = storageIssue
        self.memory = memory
        cutOff = resolvedStore?.recoverInterrupted() ?? []
        let link = Link()
        let server = ConductorServer(tools: Self.toolDefinitions) { name, arguments in
            await MainActor.run { link.center?.execute(name, arguments, byVoice: true) ?? ["error": "The assistant is not available."] }
        }
        self.server = server
        serverReady = Task { try? await server.start() }
        conductor = AgentSession(policy: ApprovalPolicy(mode: .free)) {
            var config = AgentSettings.launchConfig()
            config.helperURL = nil
            config.memoryDigest = Mind.shared.knowledge?.briefing(maxCharacters: 1200) ?? memory.digest(maxCharacters: 1200)
            let model = conductorModel()
            config.preferredModel = model.isEmpty ? nil : model
            config.conductor = ConductorSetup(systemPrompt: Self.conductorPrompt, mcpServer: server.mcpServer)
            return config
        }
        link.center = self
        conductor.onAssistantText = { [weak self] in self?.hear(chunk: $0) }
        conductor.onTurnFinished = { [weak self] _ in self?.conductorFinished() }
        restoreHistory()
    }

    var running: [VoiceTask] { tasks.filter(\.isRunning) }
    /// The tasks that have a bubble on screen: working, queued, waiting on the user, or just finished.
    var bubbles: [VoiceTask] {
        tasks.filter { task in
            !task.dismissed && (task.isRunning || task.isQueued || !task.session.pendingApprovals.isEmpty
                                || (task.finishedAt.map { Date().timeIntervalSince($0) < 25 } ?? false))
        }
    }
    var hasActive: Bool { !running.isEmpty || tasks.contains(where: \.isQueued) }
    func task(_ number: Int) -> VoiceTask? { tasks.first { $0.number == number } }
    func persistedOrigin(_ number: Int) -> String? { store?.record(number)?.origin }
    var taskStorageError: String? { storageError }

    /// Restores persisted history (without re-running external work) and lets queued tasks start within the concurrency limit.
    func activate() {
        for task in tasks where task.isQueued { task.deferStart = false }
        if AgentSettings.policy().mode == .unsupervised {
            let day = Date().addingTimeInterval(-86_400)
            for record in cutOff {
                guard let task = task(record.number), (store?.count(of: "resumed", for: record.number, since: day) ?? 0) < Self.maxResumes else { continue }
                // Work from long ago may no longer be wanted. The Continue button is there for it.
                let last = record.conversation.flatMap { AppModel.history.store?.conversation($0)?.updated } ?? record.startedAt ?? record.createdAt
                if last > day { resume(task) }
            }
        }
        cutOff = []
        pumpQueue()
    }

    private func restoreHistory() {
        guard let store else { return }
        for record in store.all(limit: Self.kept).sorted(by: { $0.number < $1.number }) {
            let task = VoiceTask(number: record.number, title: record.title, session: makeWorker())
            // What was asked and answered, so "and also…" works after a restart.
            if let saved = record.conversation.flatMap({ AppModel.history.store?.conversation($0) }) { task.session.restore(saved) }
            else if record.state != .queued { task.session.restore(Self.conversation(of: record)) }
            task.markRestored(record)
            if record.state == .queued { task.deferStart = true }
            wire(task)
            tasks.append(task)
        }
        if let highest = tasks.map(\.number).max() { focus = highest }
    }

    private static func conversation(of record: TaskRecord) -> SavedConversation {
        let outcome: TrailTurn.Outcome = switch record.state {
        case .finished: .finished
        case .failed: .failed
        default: .cancelled
        }
        var trail = TrailBuilder()
        trail.beginTurn(goal: record.instructions, at: record.startedAt ?? record.createdAt)
        if !record.result.isEmpty { trail.apply(["sessionUpdate": "agent_message_chunk", "content": ["text": .string(record.result)]], at: record.finishedAt ?? record.createdAt) }
        trail.endTurn(outcome, failure: record.error, at: record.finishedAt ?? record.createdAt)
        var lines = [SavedConversation.Line(kind: "user", text: record.instructions)]
        if !record.result.isEmpty { lines.append(.init(kind: "assistant", text: record.result)) }
        return SavedConversation(id: UUID(), kind: .chat, title: record.title, created: record.createdAt, updated: record.finishedAt ?? record.createdAt,
                                 lines: lines, turns: trail.turns)
    }

    /// Work another agent handed over waits while the day's spending limit is reached. What the user asked for does not.
    private func canStart(_ task: VoiceTask) -> Bool {
        running.count < Self.maxRunning && !(task.origin != nil && overSpendLimit())
    }

    // MARK: From the user

    /// Starts a task the user wrote. Returns what went wrong, or nil.
    /// `details` is what the assistant needs and the user already knows, such as which material it is about. It is not shown.
    func start(_ instructions: String, details: String? = nil) -> String? {
        let whole = instructions + (details.map { Self.detailsMark + $0 } ?? "")
        return execute("task_start", ["instructions": .string(whole), "title": .string(Self.shortTitle(instructions))])["error"]?.string
    }
    private static let detailsMark = "\n\n[details] "

    /// The user wrote to a task: it goes on from there, or changes course.
    func tell(_ task: VoiceTask, _ text: String) { _ = deliver(text, to: task, tag: "") }

    /// Goes on with a task that was cut off, failed or was stopped, with everything it had learned.
    func resume(_ task: VoiceTask) {
        guard !task.isActive, let record = store?.record(task.number) else { return }
        Log.attempt(.tasks, "Record a continued task") { try store?.appendEvent(task.number, kind: "resumed") }
        task.nextInstruction = LongRun.resuming(record.instructions)
        task.dismissed = false
        if canStart(task) { startTask(task); return }
        task.markQueued()
        Log.attempt(.tasks, "Queue a continued task") { try store?.updateState(task.number, state: .queued, event: "queued") }
    }

    /// Takes a task off the list. Its conversation stays in the history.
    func remove(_ task: VoiceTask) {
        guard !task.isActive else { return }
        task.session.release()
        tasks.removeAll { $0.number == task.number }
        if focus == task.number { focus = tasks.last?.number }
        Log.attempt(.tasks, "Remove a task") { try store?.delete(task.number) }
    }

    func removeFinished() { tasks.filter { !$0.isActive && !$0.canContinue }.forEach(remove) }

    func stopAll() {
        tasks.filter { $0.isActive || !$0.session.pendingApprovals.isEmpty }.forEach(cancel)
        stopSpeaking()
        conductor.cancel()
    }

    private func deliver(_ instruction: String, to task: VoiceTask, tag: String) -> JSONValue {
        focus = task.number
        let number = JSONValue.number(Double(task.number))
        if task.isQueued {
            Log.attempt(.tasks, "Record new instructions") { try store?.updateInstructions(task.number, instructions: instruction) }
            task.nextInstruction = nil
            return ["number": number, "status": "queued", "note": "The queued task's instructions were updated."]
        }
        // The job it was given stays on record, so it can still be finished after an interruption.
        Log.attempt(.tasks, "Record new instructions") { try store?.appendEvent(task.number, kind: "steered", detail: String(instruction.prefix(500))) }
        // A finished task that goes on takes a slot like any other.
        if !task.isRunning, !canStart(task) {
            task.nextInstruction = instruction
            task.markQueued()
            Log.attempt(.tasks, "Queue a continued task") { try store?.updateState(task.number, state: .queued, event: "queued") }
            return ["number": number, "status": "queued", "note": "It continues when a running task ends."]
        }
        task.markRunning()
        task.wasSentBack = false
        task.dismissed = false
        Log.attempt(.tasks, "Record a redirected task") { try store?.updateState(task.number, state: .running, startedAt: Date()) }
        task.session.send(tag + instruction, steer: true)
        return ["number": number, "status": "redirected"]
    }

    /// One spoken sentence addressed to the assistant. Stopping is handled here without a model, so it is instant and certain.
    func handle(_ text: String) {
        if WakeWordMatcher.isStopAll(text) {
            stopSpeaking()
            let all = running
            all.forEach(cancel)
            conductor.cancel()
            if !all.isEmpty { announce(Words.say(.stoppedAll, in: language(of: text))) }
            return
        }
        if WakeWordMatcher.isStop(text) {
            stopSpeaking()
            conductor.cancel()
            if let target = focusedRunning() { cancel(target); announce(Words.say(.stopped(target.number), in: language(of: text))) }
            return
        }
        spoken = ""
        let state = tasks.suffix(6).filter { !$0.dismissed || $0.isRunning || $0.isQueued }.map { "Task \($0.number) '\($0.title)': \($0.state)\($0.line.isEmpty ? "" : " — " + $0.line)" }
        let context = state.isEmpty ? "" : "\n[tasks]\n" + state.joined(separator: "\n")
        let recalled = memory.contextBlock(for: text)
        let recall = recalled.isEmpty ? "" : "\n[memories]\n" + recalled
        AppModel.lastSend = Date()
        let message = "[voice] " + text + recall + context
        Task { [weak self] in
            guard let self else { return }
            await serverReady.value
            conductor.send(message, steer: true)
        }
    }

    // MARK: Tools the conductor calls

    func execute(_ tool: String, _ arguments: JSONValue, byVoice: Bool = false) -> JSONValue {
        func number() -> VoiceTask? { arguments["number"]?.int.flatMap(task) }
        func numberOrRecord() -> Int? { arguments["number"]?.int }
        switch tool {
        case "task_start":
            guard let instructions = arguments["instructions"]?.string, !instructions.isEmpty else { return ["error": "instructions is required"] }
            guard let store else {
                return ["error": .string("Task storage is unavailable: \(storageError ?? "unknown error")")]
            }
            let title = arguments["title"]?.string ?? Self.shortTitle(instructions)
            let origin = arguments["origin"]?.string
            reap()
            let record: TaskRecord
            do {
                record = try store.create(title: title, instructions: instructions, origin: origin)
            } catch {
                return ["error": .string("Could not persist the task: \(error.localizedDescription)")]
            }
            let task = VoiceTask(number: record.number, title: title, session: makeWorker())
            task.origin = origin
            task.byVoice = byVoice
            wire(task)
            tasks.append(task)
            focus = task.number
            if canStart(task) {
                startTask(task)
                return ["number": .number(Double(task.number)), "status": "started"]
            }
            task.markQueued()
            let limited = origin != nil && overSpendLimit()
            let reason = limited ? "The user's spending limit for today is reached. It starts tomorrow, or when they raise spend.dailyLimit."
                : "Queued; it starts automatically within the concurrency limit."
            Log.attempt(.tasks, "Record a queued task") { try store.appendEvent(task.number, kind: "queued", detail: reason) }
            let position = tasks.filter(\.isQueued).sorted { $0.number < $1.number }.firstIndex(where: { $0.number == task.number }).map { $0 + 1 } ?? 1
            return ["number": .number(Double(task.number)), "status": "queued", "position": .number(Double(position)),
                    "note": .string(reason)]
        case "task_steer":
            guard let task = number() else { return ["error": "No such task."] }
            guard let instruction = arguments["instruction"]?.string, !instruction.isEmpty else { return ["error": "instruction is required"] }
            return deliver(instruction, to: task, tag: "[task] ")
        case "task_stop":
            guard let task = number() else { return ["error": "No such task."] }
            guard task.isQueued || task.isRunning || !task.session.pendingApprovals.isEmpty else {
                return ["number": .number(Double(task.number)), "status": .string(task.state), "note": "It was not running."]
            }
            cancel(task)
            return ["number": .number(Double(task.number)), "status": "stopped"]
        case "session_end":
            endSession()
            return ["status": "session_closed"]
        case "listening_off":
            turnListeningOff()
            return ["status": "listening_off"]
        case "task_stop_all":
            tasks.filter { $0.isQueued || $0.isRunning || !$0.session.pendingApprovals.isEmpty }.forEach(cancel)
            return ["status": "stopped_all"]
        case "task_list":
            return .array(tasks.map(describe))
        case "task_history":
            guard let store else {
                return ["error": .string("Task storage is unavailable: \(storageError ?? "unknown error")")]
            }
            let limit = min(max(arguments["limit"]?.int ?? 20, 1), 100)
            if let n = numberOrRecord() {
                guard let record = store.record(n) else { return ["error": "No such task."] }
                return ["task": Self.recordValue(record), "events": .array(store.events(for: n).map(Self.eventValue))]
            }
            return ["tasks": .array(store.all(limit: limit).map(Self.recordValue))]
        case "task_result":
            if let task = number() {
                var info: [String: JSONValue] = ["number": .number(Double(task.number)), "state": .string(task.state), "result": .string(String(task.result.prefix(4000)))]
                if let origin = task.origin { info["origin"] = .string(origin) }
                if let error = task.failureText { info["error"] = .string(error) }
                return .object(info)
            }
            guard let store else {
                return ["error": .string("Task storage is unavailable: \(storageError ?? "unknown error")")]
            }
            guard let n = numberOrRecord(), let record = store.record(n) else { return ["error": "No such task."] }
            return ["number": .number(Double(record.number)), "state": .string(record.state.rawValue), "result": .string(String(record.result.prefix(4000))),
                    "origin": record.origin.map { .string($0) } ?? .null, "error": record.error.map { .string($0) } ?? .null]
        case "memory_recall":
            let notes = memory.search(arguments["query"]?.string ?? "", limit: arguments["limit"]?.int ?? 10)
            return .array(notes.map { ["id": .string($0.id), "text": .string($0.text), "tags": .array($0.tags.map { .string($0) }),
                                          "origin": .string($0.origin), "saved": .string(ISO8601DateFormatter().string(from: $0.created))] })
        case "memory_remember":
            guard let text = arguments["text"]?.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ["error": "text is required"] }
            do {
                let note = try memory.remember(text, tags: arguments["tags"]?.array?.compactMap(\.string) ?? [], origin: "conductor")
                return ["saved": true, "id": .string(note.id), "origin": .string(note.origin)]
            } catch {
                return ["error": .string(error.localizedDescription)]
            }
        case "task_approval":
            guard let task = number(), let entry = task.session.pendingApprovals.first else { return ["error": "That task is not waiting for approval."] }
            let allow = arguments["allow"]?.bool ?? false
            if allow, let call = entry.call, ApprovalPolicy.risk(of: call) == .high {
                return ["error": "This action is high risk. Tell the user to approve it on screen."]
            }
            _ = task.session.respond(toPermission: entry.id, allow: allow)
            return ["status": allow ? "approved" : "denied"]
        default:
            return ["error": .string("Unknown tool: \(tool)")]
        }
    }

    private func describe(_ task: VoiceTask) -> JSONValue {
        var info: [String: JSONValue] = ["number": .number(Double(task.number)), "title": .string(task.title), "state": .string(task.state)]
        if let origin = task.origin { info["origin"] = .string(origin) }
        if task.isRunning { info["doing"] = .string(task.session.activity) }
        if task.isQueued {
            let queued = tasks.filter(\.isQueued).sorted { $0.number < $1.number }
            if let index = queued.firstIndex(where: { $0.number == task.number }) { info["position"] = .number(Double(index + 1)) }
        }
        if let entry = task.session.pendingApprovals.first {
            info["approval_for"] = .string(entry.text)
            if let call = entry.call { info["risk"] = .string(ApprovalPolicy.risk(of: call).rawValue) }
        }
        if !task.result.isEmpty { info["result_preview"] = .string(TrailText.firstSentence(task.result, limit: 200)) }
        return .object(info)
    }

    private static func recordValue(_ record: TaskRecord) -> JSONValue {
        ["number": .number(Double(record.number)), "title": .string(record.title), "instructions": .string(record.instructions),
         "origin": record.origin.map { .string($0) } ?? .null, "state": .string(record.state.rawValue),
         "result": .string(String(record.result.prefix(4000))), "error": record.error.map { .string($0) } ?? .null,
         "createdAt": .string(ISO8601DateFormatter().string(from: record.createdAt)),
         "finishedAt": record.finishedAt.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null]
    }

    private static func eventValue(_ event: TaskEvent) -> JSONValue {
        ["id": .number(Double(event.id)), "at": .string(ISO8601DateFormatter().string(from: event.at)),
         "kind": .string(event.kind), "detail": .string(event.detail)]
    }

    private func startTask(_ task: VoiceTask) {
        guard let store, let record = store.record(task.number) else { return }
        let now = Date()
        Log.attempt(.tasks, "Record a started task") { try store.updateState(task.number, state: .running, startedAt: now, finishedAt: nil, event: "started") }
        task.markRunning()
        task.wasSentBack = false
        focus = task.number
        let instruction = task.nextInstruction ?? record.instructions
        let continued = instruction == LongRun.resuming(record.instructions)
        task.nextInstruction = nil
        // "[task]" asks for an answer short enough to be read aloud.
        let visible = instruction.range(of: Self.detailsMark).map { String(instruction[..<$0.lowerBound]) }
        task.session.send((task.byVoice || task.origin != nil ? "[task] " : "") + instruction,
                          shownAs: continued ? String(localized: "Continue: \(task.title)") : visible)
    }

    private func pumpQueue() {
        while let next = tasks.filter({ $0.isQueued && !$0.deferStart && canStart($0) }).sorted(by: { $0.number < $1.number }).first {
            startTask(next)
        }
    }

    private func cancel(_ target: VoiceTask) {
        if target.isQueued {
            target.markStopped()
            Log.attempt(.tasks, "Record a task’s state") { try store?.updateState(target.number, state: .stopped, error: "Stopped before starting.", finishedAt: Date(), event: "stopped") }
            pumpQueue()
            return
        }
        // Already over: its result stays as it is.
        guard target.isRunning || !target.session.pendingApprovals.isEmpty else { return }
        target.stoppedByUser = true
        Log.attempt(.tasks, "Record a task’s state") { try store?.updateState(target.number, state: .stopped, event: "stop_requested") }
        target.session.cancel()
    }

    private func focusedRunning() -> VoiceTask? {
        if let focus, let task = task(focus), task.isRunning { return task }
        return running.last
    }

    // MARK: Tasks reporting back

    private func wire(_ task: VoiceTask) {
        let session = task.session
        session.perceptionScopeID = "task-\(task.number)"
        session.onPerceptionSignal = { signal in
            PerceptionService.shared.handle(signal)
        }
        task.onStop = { [weak self, weak task] in
            guard let self, let task else { return }
            self.cancel(task)
        }
        session.onNeedsAttention = { [weak self, weak task] entry in
            guard let self, let task else { return }
            Log.attempt(.tasks, "Record a task’s state") { try self.store?.updateState(task.number, state: .waitingForApproval, event: "waiting_approval") }
            Notifier.approvalNeeded(entry)
            let risk = entry.call.map { ApprovalPolicy.risk(of: $0).rawValue } ?? "unknown"
            let from = task.origin.map { " (asked by \($0))" } ?? ""
            notify("Task \(task.number) '\(task.title)'\(from) is waiting for the user's approval to: \(entry.text) (risk: \(risk)). Tell the user what it wants and ask. If they agree, call task_approval.")
        }
        session.onPermissionResolved = { [weak self, weak task] entry in
            Notifier.remove([entry.id.uuidString])
            guard let self, let task, !task.stoppedByUser, task.isRunning else { return }
            Log.attempt(.tasks, "Record a task’s state") { try self.store?.updateState(task.number, state: .running, event: "approval_resolved") }
        }
        session.onActivity = { event in AppModel.activity.append(event) }
        session.isBackground = true
        session.onSave = { [weak self, weak task] conversation in
            AppModel.history.save(conversation)
            guard let self, let task, task.conversation != conversation.id else { return }
            task.conversation = conversation.id
            Log.attempt(.tasks, "Link a task to its conversation") { try self.store?.setConversation(task.number, conversation.id) }
        }
        session.onTurnFinished = { [weak self, weak task] answer in
            guard let self, let task else { return }
            let outcome = session.trail.current?.outcome
            if outcome == .finished, !task.stoppedByUser, !task.wasSentBack, session.policy.mode == .unsupervised, let turn = session.trail.current, turn.steps.count >= 3,
               ConfigStore().bool("monitors.review"), let model = Mind.shared.model {
                task.isChecking = true
                Task { @MainActor in
                    // What was asked first, and what the user added since.
                    let request = [self.store?.record(task.number)?.instructions, turn.goal].compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: "\n\n")
                    let wrong = WorkReview.contradictions(answer: answer, turn: turn)
                    let verdict = await WorkReview.ask(model, request: request, turn: turn, answer: answer, contradictions: wrong)
                    task.isChecking = false
                    // The user wrote to it meanwhile: that message has its own ending.
                    guard !session.isBusy else { return }
                    if let verdict, !verdict.complete, !task.stoppedByUser {
                        task.wasSentBack = true
                        Log.attempt(.tasks, "Record a check") { try self.store?.appendEvent(task.number, kind: "sent_back", detail: verdict.missing) }
                        session.send("[system] An independent check of your work says something is missing: \(verdict.missing)\nLook for yourself. If it is right, finish it. If it is wrong, say why in one sentence. Then give the complete final answer again.",
                                     shownAs: String(localized: "Check of the result: \(verdict.missing)"))
                        return
                    }
                    self.close(task, answer: answer)
                }
                return
            }
            close(task, answer: answer)
        }
    }

    /// The task is over: keeps its result, lets the next one start and tells the user.
    private func close(_ task: VoiceTask, answer: String) {
        let session = task.session
        let outcome = session.trail.current?.outcome
        let failure = session.trail.current?.failure
        let state: TaskStatus = task.stoppedByUser ? .stopped : (outcome == .failed ? .failed : (outcome == .cancelled ? .stopped : .finished))
        task.markFinished(result: answer)
        Log.attempt(.tasks, "Record a task’s state") { try self.store?.updateState(task.number, state: state, result: answer, error: state == .failed ? failure : nil, finishedAt: Date(), event: state.rawValue) }
        pumpQueue()
        // Work another agent asked for reports back to that agent, not out loud to the user.
        guard !task.stoppedByUser, task.origin == nil else { return }
        guard task.byVoice else {
            if outcome != .cancelled {
                Notifier.post(id: UUID(), heading: outcome == .failed ? String(localized: "Task failed: \(task.title)") : String(localized: "Task done: \(task.title)"),
                              body: task.line, open: "task:\(task.number)")
            }
            return
        }
        switch outcome {
        case .failed: notify("Task \(task.number) '\(task.title)' failed: \(failure ?? "unknown error").")
        case .cancelled: break
        default: notify("Task \(task.number) '\(task.title)' finished. Result: \(String(answer.prefix(900)))")
        }
    }

    /// Tells the conductor something happened. It is delivered as soon as the conductor is free, and not while it is mid-sentence.
    private func notify(_ event: String) {
        events.append(event)
        deliverEvents()
    }

    private func deliverEvents() {
        guard !events.isEmpty, !conductor.isBusy else { return }
        let batch = events
        events = []
        spoken = ""
        Task { [weak self] in
            guard let self else { return }
            await serverReady.value
            conductor.send("[event] " + batch.joined(separator: "\n"))
        }
    }

    // MARK: Speaking the conductor's words

    /// Speaks each sentence as soon as it is complete, so the assistant starts talking while the rest is still being written.
    private func hear(chunk: String) {
        spoken += chunk
        // A full stop only counts once whitespace follows it, so "3.5" is not cut in two.
        while let end = spoken.range(of: #"[.!?…]+\s+|\n\n"#, options: .regularExpression) {
            let sentence = String(spoken[..<end.upperBound])
            spoken = String(spoken[end.upperBound...])
            say(sentence)
        }
    }

    private func conductorFinished() {
        let rest = spoken
        spoken = ""
        say(rest)
        deliverEvents()
    }

    private func say(_ sentence: String) {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.lowercased().trimmingCharacters(in: .punctuationCharacters) != "quiet" else { return }
        announce(text)
    }

    // MARK: Housekeeping

    /// Called every few seconds: says what long tasks are doing, hands over events, and lets go of old finished tasks.
    func tick() {
        let interval = progressSeconds()
        if interval > 0 {
            for task in running where Date().timeIntervalSince(task.lastSpokenProgress) > Double(interval) && task.session.pendingApprovals.isEmpty {
                task.lastSpokenProgress = Date()
                let language = language(of: task.title)
                var doing = task.line
                guard !doing.isEmpty, doing != String(localized: "Thinking…"), doing != String(localized: "Starting…") else { continue }
                // Long lines do not read well aloud.
                if doing.count > 90 { doing = language == "pt" ? "executando um comando" : "running a command" }
                announce(Words.say(.progress(task.number, doing), in: language))
            }
        }
        deliverEvents()
        pumpQueue()
        reap()
    }

    /// Finished tasks free their agent process after a while. The conversation stays, so "and also…" still works.
    private func reap() {
        for task in tasks where !task.isRunning && !task.isQueued {
            if let finished = task.finishedAt, Date().timeIntervalSince(finished) > 600 { task.session.release() }
        }
        if tasks.count > Self.kept {
            let drop = tasks.filter { !$0.isRunning && !$0.isQueued }.prefix(tasks.count - Self.kept)
            drop.forEach { $0.session.release() }
            tasks.removeAll { task in drop.contains { $0.number == task.number } }
        }
    }

    static func shortTitle(_ request: String) -> String {
        let words = request.split(whereSeparator: \.isWhitespace).prefix(8).joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!? "))
    }

    private func language(of text: String) -> String {
        NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue == "pt" ? "pt" : "en"
    }

    // MARK: Definition

    static let conductorPrompt = """
    You are the voice of Mac Assistant. You talk with the user out loud and you hand all real work to background tasks. \
    You have no tools except the task tools, and you never do the work yourself, so you are always free to listen.

    How you speak: your words are read aloud. Use one to three short, natural sentences. No lists, no markdown, no code, no tool names. \
    Answer in the language the user speaks, usually Brazilian Portuguese or English. Be warm and brief, like a capable assistant, not a robot.

    When the user asks for something that takes work (searching, opening or reading things on the Mac, writing, checking, \
    computing, anything with a result): call task_start right away, with a short title and instructions that stand alone, \
    because the task cannot hear the conversation. Put every detail the user gave you in the instructions. Then say in a few words what you started. \
    Several tasks can run at the same time. Never say you cannot do two things at once, and never wait for a task.
    If the user only chats or asks something you know, answer directly without a task.

    The conversation stays open after the user calls you, so they keep talking without a wake phrase and may mix several things. \
    Decide for each sentence:
    - It builds on a task, running or already finished (it continues, corrects, refines or uses its result: "agora abre meu perfil" after a task that opened a site, \
    "na verdade só HJC", "e também no eBay", "resume isso"): call task_steer on that task with the complete new instruction, including what it already did and what still applies. \
    A finished task keeps its context, so steering it continues the same work.
    - It is a different job that has nothing to do with the tasks: call task_start, even while others run.
    - It is chat or a question you can answer: answer directly.
    - It is not meant for you (people talking nearby, the TV, half a sentence, a thought out loud): reply with exactly: quiet
    If it is truly unclear which task they mean, ask one very short question. \
    To stop one task call task_stop, to stop everything call task_stop_all.
    Only talk about tasks that appear in the [tasks] list or in tool results. Never invent a task, a result or something you did. \
    If there is no [tasks] list, no task exists.
    When the user says goodbye, thanks you to finish, or says that is all, say a short farewell and call session_end. \
    If they ask you to stop listening or turn off the microphone, say so briefly and call listening_off.

    Each message from the user ends with a [tasks] list of what is running or finished. Use it, or call task_list or task_result, \
    when they ask how things are going or what the result was. Say what each task is doing in plain words. A task may be queued \
    when four are already running; it starts by itself when a slot frees. Use task_history when someone asks what happened before.

    Memory: the system prompt and a [memories] block may include durable facts about the user. Use memory_recall to look up \
    anything else they told you before, and memory_remember when they ask you to remember a preference or fact. Never invent memories.

    Messages that start with [event] come from the system, not from the user: a task finished, failed, or needs an approval. \
    Tell the user the news in your own words, briefly, with the useful result and no more. When the user must approve something, say what it wants and ask; \
    only after they say yes call task_approval. Never approve on your own. If an event needs nothing said, reply with exactly: quiet
    """

    static let toolDefinitions: [JSONValue] = {
        func tool(_ name: String, _ description: String, _ properties: [String: JSONValue] = [:], required: [String] = []) -> JSONValue {
            ["name": .string(name), "description": .string(description),
             "inputSchema": ["type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) })]]
        }
        let number: JSONValue = ["type": "integer", "description": "The task number."]
        return [
            tool("task_start", "Start a background task and return at once. The task is an agent with full access to the Mac that works on its own.",
                 ["title": ["type": "string", "description": "Three to six words naming the task."],
                  "instructions": ["type": "string", "description": "Complete, self-contained instructions with every detail the user gave."]],
                 required: ["title", "instructions"]),
            tool("task_steer", "Change a running task: the user corrected it, added to it or changed the plan. The task stops where it is and continues from the new instruction, keeping what it already learned.",
                 ["number": number, "instruction": ["type": "string", "description": "The full new instruction, including what still applies from before."]],
                 required: ["number", "instruction"]),
            tool("task_stop", "Stop one task.", ["number": number], required: ["number"]),
            tool("task_stop_all", "Stop every running task."),
            tool("session_end", "Close the voice session: the user said goodbye, thanks, that is all, or asked you to stop listening for now. Say a short farewell in the same reply. Tasks keep running."),
            tool("listening_off", "Stop listening altogether, including for the wake phrase, until the user turns it back on in the menu bar. Only when they explicitly ask you to stop listening or turn off the microphone."),
            tool("task_list", "List all tasks with their state, what each is doing and any approval it waits for."),
            tool("task_result", "Get the full result of a task.", ["number": number], required: ["number"]),
            tool("task_history", "Read the persisted record and event history of a task, or recent task history when number is omitted.",
                 ["number": number, "limit": ["type": "integer", "description": "Maximum recent tasks when number is omitted."]]),
            tool("memory_recall", "Search durable memories about the user, with their origin. An empty query returns the newest.",
                 ["query": ["type": "string", "description": "Words to look for."], "limit": ["type": "integer", "description": "Default 10."]]),
            tool("memory_remember", "Save a durable fact or preference about the user. Do not save secrets.",
                 ["text": ["type": "string", "description": "The fact, as a short sentence."], "tags": ["type": "array", "items": ["type": "string"]]], required: ["text"]),
            tool("task_approval", "Answer a task's approval request, only after the user said yes or no.",
                 ["number": number, "allow": ["type": "boolean", "description": "true to allow, false to deny."]], required: ["number", "allow"]),
        ]
    }()
}

/// Short fixed lines the app says on its own, without a model.
enum Words {
    enum Line { case stopped(Int), stoppedAll, progress(Int, String) }

    static func say(_ line: Line, in language: String) -> String {
        let pt = language == "pt"
        switch line {
        case .stopped(let n): return pt ? "Parei a tarefa \(n)." : "Stopped task \(n)."
        case .stoppedAll: return pt ? "Parei tudo." : "Stopped everything."
        case .progress(let n, let doing): return pt ? "Tarefa \(n) ainda em andamento: \(doing)." : "Task \(n) is still going: \(doing)."
        }
    }
}
