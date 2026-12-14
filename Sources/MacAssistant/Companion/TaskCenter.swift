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
    let startedAt = Date()
    private(set) var finishedAt: Date?
    private(set) var result = ""
    var lastSpokenProgress = Date()
    var stoppedByUser = false
    /// The user closed this task's bubble.
    var dismissed = false
    /// Which other agent asked for this task ("codex", "claude"), or nil when the user did.
    var origin: String?
    var displayTitle: String { origin.map { "\($0.capitalized) · \(title)" } ?? title }
    nonisolated var id: Int { number }
    var isRunning: Bool { session.isBusy }

    init(number: Int, title: String, session: AgentSession) {
        self.number = number
        self.title = title
        self.session = session
    }

    func markFinished(result: String) { finishedAt = Date(); self.result = result }
    func markRunning() { finishedAt = nil; stoppedByUser = false; lastSpokenProgress = Date() }

    func stop() { stoppedByUser = true; session.cancel() }

    /// How far along, from the plan the task wrote for itself, or from its steps.
    var progress: (done: Int, total: Int)? { session.trail.current?.progress }

    /// What the task is doing now, in plain words, for its bubble.
    var line: String {
        switch state {
        case "waiting_for_approval": return "Waiting for your approval"
        case "running":
            guard let turn = session.trail.current else { return "Starting…" }
            if let step = turn.steps.last(where: { $0.state == .running }) {
                return step.title.hasPrefix("$") ? "Running a command" : TrailLabel.step(step)
            }
            return turn.items.first(where: { $0.state == .running })?.title ?? "Thinking…"
        case "finished": return result.isEmpty ? "Done" : TrailText.firstSentence(Speaker.plain(result), limit: 160)
        case "failed": return session.trail.current?.failure ?? "Something went wrong"
        case "stopped": return "Stopped"
        default: return ""
        }
    }

    var elapsedLabel: String {
        let seconds = Int((finishedAt ?? Date()).timeIntervalSince(startedAt))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    var state: String {
        if session.pendingApprovals.first != nil { return "waiting_for_approval" }
        if isRunning { return "running" }
        if stoppedByUser { return "stopped" }
        if session.trail.current?.outcome == .failed { return "failed" }
        return finishedAt == nil ? "idle" : "finished"
    }
}

/// The voice of the assistant and the desk that hands work out. The user talks to a conductor, an agent with no tools of its own
/// except the ones here: start a task, redirect it, stop it, ask how it is going. It never does the work, so it is always free to listen.
@MainActor @Observable
final class TaskCenter {
    static let maxRunning = 4

    private(set) var tasks: [VoiceTask] = []
    /// The most recently started or redirected task. A bare "stop" means this one.
    private(set) var focus: Int?
    /// The conversation with the user. Opens in the sidebar as "Voice".
    let conductor: AgentSession

    private var nextNumber = 1
    private let makeWorker: () -> AgentSession
    private let progressSeconds: () -> Int
    private var server: ConductorServer
    private var serverReady: Task<Void, Never>
    private var events: [String] = []
    private var spoken = ""

    /// Speaks a line. Set by the voice controller, which holds it until the user has finished talking.
    var announce: (String) -> Void = { _ in }
    var stopSpeaking: () -> Void = {}
    var endSession: () -> Void = {}
    var turnListeningOff: () -> Void = {}

    private final class Link: @unchecked Sendable { weak var center: TaskCenter? }

    init(makeWorker: @escaping () -> AgentSession, progressSeconds: @escaping () -> Int, conductorModel: @escaping () -> String) {
        self.makeWorker = makeWorker
        self.progressSeconds = progressSeconds
        let link = Link()
        let server = ConductorServer(tools: Self.toolDefinitions) { name, arguments in
            await MainActor.run { link.center?.execute(name, arguments) ?? ["error": "The assistant is not available."] }
        }
        self.server = server
        serverReady = Task { try? await server.start() }
        conductor = AgentSession(policy: ApprovalPolicy(mode: .free)) {
            var config = AgentSettings.launchConfig()
            config.helperURL = nil
            config.memoryDigest = ""
            let model = conductorModel()
            config.preferredModel = model.isEmpty ? nil : model
            config.conductor = ConductorSetup(systemPrompt: Self.conductorPrompt, mcpServer: server.mcpServer)
            return config
        }
        link.center = self
        conductor.onAssistantText = { [weak self] in self?.hear(chunk: $0) }
        conductor.onTurnFinished = { [weak self] _ in self?.conductorFinished() }
    }

    var running: [VoiceTask] { tasks.filter(\.isRunning) }
    /// The tasks that have a bubble on screen: working, waiting on the user, or just finished.
    var bubbles: [VoiceTask] {
        tasks.filter { task in
            !task.dismissed && (task.isRunning || !task.session.pendingApprovals.isEmpty
                                || (task.finishedAt.map { Date().timeIntervalSince($0) < 25 } ?? false))
        }
    }
    var hasActive: Bool { !running.isEmpty }
    func task(_ number: Int) -> VoiceTask? { tasks.first { $0.number == number } }

    // MARK: From the user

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
        let state = tasks.suffix(6).filter { !$0.dismissed || $0.isRunning }.map { "Task \($0.number) '\($0.title)': \($0.state)\($0.line.isEmpty ? "" : " — " + $0.line)" }
        let context = state.isEmpty ? "" : "\n[tasks]\n" + state.joined(separator: "\n")
        AppModel.lastSend = Date()
        let message = "[voice] " + text + context
        Task { [weak self] in
            guard let self else { return }
            await serverReady.value
            conductor.send(message, steer: true)
        }
    }

    // MARK: Tools the conductor calls

    func execute(_ tool: String, _ arguments: JSONValue) -> JSONValue {
        func number() -> VoiceTask? { arguments["number"]?.int.flatMap(task) }
        switch tool {
        case "task_start":
            guard let instructions = arguments["instructions"]?.string, !instructions.isEmpty else { return ["error": "instructions is required"] }
            guard running.count < Self.maxRunning else { return ["error": .string("Already running \(Self.maxRunning) tasks. Stop one or wait.")] }
            let title = arguments["title"]?.string ?? Self.shortTitle(instructions)
            reap()
            let task = VoiceTask(number: nextNumber, title: title, session: makeWorker())
            task.origin = arguments["origin"]?.string
            nextNumber += 1
            wire(task)
            tasks.append(task)
            focus = task.number
            task.session.send("[task] " + instructions)
            return ["number": .number(Double(task.number)), "status": "started"]
        case "task_steer":
            guard let task = number() else { return ["error": "No such task."] }
            guard let instruction = arguments["instruction"]?.string, !instruction.isEmpty else { return ["error": "instruction is required"] }
            focus = task.number
            task.markRunning()
            task.session.send("[task] " + instruction, steer: true)
            return ["number": .number(Double(task.number)), "status": "redirected"]
        case "task_stop":
            guard let task = number() else { return ["error": "No such task."] }
            cancel(task)
            return ["number": .number(Double(task.number)), "status": "stopped"]
        case "session_end":
            endSession()
            return ["status": "session_closed"]
        case "listening_off":
            turnListeningOff()
            return ["status": "listening_off"]
        case "task_stop_all":
            running.forEach(cancel)
            return ["status": "stopped_all"]
        case "task_list":
            return .array(tasks.map(describe))
        case "task_result":
            guard let task = number() else { return ["error": "No such task."] }
            return ["number": .number(Double(task.number)), "state": .string(task.state), "result": .string(String(task.result.prefix(4000)))]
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
        if task.isRunning { info["doing"] = .string(task.session.activity) }
        if let entry = task.session.pendingApprovals.first {
            info["approval_for"] = .string(entry.text)
            if let call = entry.call { info["risk"] = .string(ApprovalPolicy.risk(of: call).rawValue) }
        }
        if !task.result.isEmpty { info["result_preview"] = .string(TrailText.firstSentence(task.result, limit: 200)) }
        return .object(info)
    }

    private func cancel(_ target: VoiceTask) {
        target.stoppedByUser = true
        target.session.cancel()
    }

    private func focusedRunning() -> VoiceTask? {
        if let focus, let task = task(focus), task.isRunning { return task }
        return running.last
    }

    // MARK: Tasks reporting back

    private func wire(_ task: VoiceTask) {
        let session = task.session
        session.onNeedsAttention = { [weak self, weak task] entry in
            guard let self, let task else { return }
            Notifier.approvalNeeded(entry)
            let risk = entry.call.map { ApprovalPolicy.risk(of: $0).rawValue } ?? "unknown"
            let from = task.origin.map { " (asked by \($0))" } ?? ""
            notify("Task \(task.number) '\(task.title)'\(from) is waiting for the user's approval to: \(entry.text) (risk: \(risk)). Tell the user what it wants and ask. If they agree, call task_approval.")
        }
        session.onPermissionResolved = { entry in Notifier.remove([entry.id.uuidString]) }
        session.onActivity = { event in AppModel.activity.append(event) }
        session.onTurnFinished = { [weak self, weak task] answer in
            guard let self, let task else { return }
            task.markFinished(result: answer)
            // Work another agent asked for reports back to that agent, not out loud to the user.
            guard !task.stoppedByUser, task.origin == nil else { return }
            switch session.trail.current?.outcome {
            case .failed: notify("Task \(task.number) '\(task.title)' failed: \(session.trail.current?.failure ?? "unknown error").")
            case .cancelled: break
            default: notify("Task \(task.number) '\(task.title)' finished. Result: \(String(answer.prefix(900)))")
            }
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
                guard !doing.isEmpty, doing != "Thinking…", doing != "Starting…" else { continue }
                // Long lines do not read well aloud.
                if doing.count > 90 { doing = language == "pt" ? "executando um comando" : "running a command" }
                announce(Words.say(.progress(task.number, doing), in: language))
            }
        }
        deliverEvents()
        reap()
    }

    /// Finished tasks keep their conversation for a while, so "and also…" works, then free the agent process.
    private func reap() {
        for task in tasks where !task.isRunning {
            if let finished = task.finishedAt, Date().timeIntervalSince(finished) > 600 { task.session.newChat() }
        }
        if tasks.count > 8 {
            let drop = tasks.filter { !$0.isRunning }.prefix(tasks.count - 8)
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
    when they ask how things are going or what the result was. Say what each task is doing in plain words.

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
