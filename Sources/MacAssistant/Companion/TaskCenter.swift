import AppKit
import AssistantCore
import NaturalLanguage

/// One thing the user delegated by voice. Each task is its own agent session, so tasks run side by side
/// and the user can redirect any of them without waiting for the others.
@MainActor @Observable
final class VoiceTask: Identifiable {
    nonisolated let number: Int
    let title: String
    let session: AgentSession
    let startedAt = Date()
    private(set) var finishedAt: Date?
    var lastSpokenProgress = Date()
    var stoppedByUser = false
    nonisolated var id: Int { number }
    var isRunning: Bool { session.isBusy }

    init(number: Int, title: String, session: AgentSession) {
        self.number = number
        self.title = title
        self.session = session
    }

    func markFinished() { finishedAt = Date() }
    func markRunning() { finishedAt = nil; stoppedByUser = false; lastSpokenProgress = Date() }
}

/// Runs spoken delegations: starts tasks, redirects them mid-way, answers "how is it going", and says what each one is doing.
/// Nothing here calls a model except the tasks themselves, so interrupting is instant.
@MainActor @Observable
final class TaskCenter {
    static let maxRunning = 4

    private(set) var tasks: [VoiceTask] = []
    /// The task the user most recently started or redirected. "Stop" and "actually…" mean this one.
    private(set) var focus: Int?
    /// A finished task that ended with a question: the next thing the user says is probably the answer.
    private var awaitingReply: (task: Int, until: Date)?
    private var nextNumber = 1
    private let makeSession: () -> AgentSession
    private let progressSeconds: () -> Int

    /// Speaks a line. Set by the voice controller, which holds it until the user has finished talking.
    var announce: (String) -> Void = { _ in }
    var stopSpeaking: () -> Void = {}

    init(makeSession: @escaping () -> AgentSession, progressSeconds: @escaping () -> Int) {
        self.makeSession = makeSession
        self.progressSeconds = progressSeconds
    }

    var running: [VoiceTask] { tasks.filter(\.isRunning) }
    var hasActive: Bool { !running.isEmpty }
    var pendingApproval: (task: VoiceTask, entry: AgentEntry)? {
        for task in tasks { if let entry = task.session.pendingApprovals.first { return (task, entry) } }
        return nil
    }

    func task(_ number: Int) -> VoiceTask? { tasks.first { $0.number == number } }

    // MARK: Speech

    /// Handles one spoken sentence addressed to the assistant.
    func handle(_ text: String) {
        let intent = VoiceIntentParser.parse(text, hasPendingApproval: pendingApproval != nil, hasActiveTasks: hasActive)
        switch intent {
        case .delegate(let request):
            if let reply = pendingReplyTarget() { follow(up: reply, with: request) } else { start(request) }
        case .steer(let number, let request):
            steer(number, request)
        case .stop(let number):
            stopSpeaking()
            if let target = number.flatMap(task) ?? focusedRunning() { cancel(target) }
        case .stopAll:
            stopSpeaking()
            let all = running
            all.forEach(cancel)
            if !all.isEmpty { announce(Words.say(.stoppedAll, in: language(of: text))) }
        case .status(let number):
            announce(statusReport(number.flatMap(task), language: language(of: text)))
        case .approve: answerApproval(allow: true, language: language(of: text))
        case .deny: answerApproval(allow: false, language: language(of: text))
        }
    }

    // MARK: Tasks

    private func start(_ request: String) {
        let language = language(of: request)
        guard running.count < Self.maxRunning else {
            announce(Words.say(.tooMany(Self.maxRunning), in: language))
            return
        }
        reap()
        let session = makeSession()
        let task = VoiceTask(number: nextNumber, title: Self.shortTitle(request), session: session)
        nextNumber += 1
        wire(task)
        tasks.append(task)
        focus = task.number
        AppModel.lastSend = Date()
        session.send("[voice] " + request)
        announce(Words.say(.started(task.number, task.title), in: language))
    }

    private func steer(_ number: Int?, _ request: String) {
        let language = language(of: request)
        guard let target = number.flatMap(task) ?? focusedAny() else { start(request); return }
        focus = target.number
        target.markRunning()
        target.session.send("[voice] " + request, steer: true)
        announce(Words.say(.redirected(target.number), in: language))
    }

    /// The user answered a question a finished task asked: continue that task instead of starting a new one.
    private func follow(up target: VoiceTask, with request: String) {
        awaitingReply = nil
        focus = target.number
        target.markRunning()
        target.session.send("[voice] " + request, steer: true)
    }

    private func pendingReplyTarget() -> VoiceTask? {
        guard let waiting = awaitingReply, waiting.until > Date(), let target = task(waiting.task), !target.isRunning else { return nil }
        return target
    }

    private func cancel(_ target: VoiceTask) {
        target.stoppedByUser = true
        target.session.cancel()
        announce(Words.say(.stopped(target.number), in: language(of: target.title)))
    }

    private func focusedRunning() -> VoiceTask? {
        if let focus, let task = task(focus), task.isRunning { return task }
        return running.last
    }

    private func focusedAny() -> VoiceTask? {
        if let focus, let task = task(focus) { return task }
        return tasks.last
    }

    private func answerApproval(allow: Bool, language: String) {
        guard let (task, entry) = pendingApproval else { return }
        if allow, let call = entry.call, ApprovalPolicy.risk(of: call) == .high {
            announce(Words.say(.sensitive, in: language))
            return
        }
        _ = task.session.respond(toPermission: entry.id, allow: allow)
        announce(Words.say(allow ? .approved : .denied, in: language))
    }

    private func statusReport(_ only: VoiceTask?, language: String) -> String {
        let list = only.map { [$0] } ?? running
        guard !list.isEmpty else { return Words.say(.nothingRunning, in: language) }
        return list.map { task in
            let doing = task.session.activity
            return Words.say(.taskStatus(task.number, task.title, doing, task.isRunning), in: language)
        }.joined(separator: " ")
    }

    // MARK: Events

    private func wire(_ task: VoiceTask) {
        let session = task.session
        session.onNeedsAttention = { [weak self, weak task] entry in
            guard let self, let task else { return }
            Notifier.approvalNeeded(entry)
            announce(Words.say(.needsApproval(task.number, entry.text), in: language(of: task.title)))
        }
        session.onPermissionResolved = { entry in Notifier.remove([entry.id.uuidString]) }
        session.onActivity = { event in AppModel.activity.append(event) }
        session.onTurnFinished = { [weak self, weak task] answer in
            guard let self, let task else { return }
            task.markFinished()
            guard !task.stoppedByUser else { return }
            let language = language(of: answer.isEmpty ? task.title : answer)
            let outcome = session.trail.current?.outcome
            if outcome == .failed {
                announce(Words.say(.failed(task.number), in: language))
            } else if outcome == .cancelled {
                return
            } else {
                announce(Words.say(.done(task.number, Self.spoken(answer)), in: language))
                if answer.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") {
                    awaitingReply = (task.number, Date().addingTimeInterval(60))
                }
            }
        }
    }

    /// Called every few seconds: says what long-running tasks are doing, and lets go of old finished ones.
    func tick() {
        let interval = progressSeconds()
        if interval > 0 {
            for task in running where Date().timeIntervalSince(task.lastSpokenProgress) > Double(interval) && task.session.pendingApprovals.isEmpty {
                task.lastSpokenProgress = Date()
                let doing = task.session.activity
                guard !doing.isEmpty, doing != "Thinking…" else { continue }
                announce(Words.say(.progress(task.number, doing), in: language(of: task.title)))
            }
        }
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

    // MARK: Text

    static func shortTitle(_ request: String) -> String {
        let words = request.split(whereSeparator: \.isWhitespace).prefix(8).joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!? "))
    }

    /// What is read aloud from a final answer: the opening sentences, never a wall of text.
    static func spoken(_ answer: String) -> String {
        let plain = Speaker.plain(answer)
        guard plain.count > 280 else { return plain }
        return TrailText.firstSentence(plain, limit: 280)
    }

    private func language(of text: String) -> String {
        NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue == "pt" ? "pt" : "en"
    }
}

/// The short lines the assistant says about its own tasks, in Portuguese or English.
enum Words {
    enum Line {
        case started(Int, String), redirected(Int), stopped(Int), stoppedAll, tooMany(Int), nothingRunning
        case taskStatus(Int, String, String, Bool), needsApproval(Int, String), done(Int, String), failed(Int), progress(Int, String)
        case approved, denied, sensitive
    }

    static func say(_ line: Line, in language: String) -> String {
        let pt = language == "pt"
        switch line {
        case .started(let n, let title): return pt ? "Tarefa \(n): \(title)." : "Task \(n): \(title)."
        case .redirected(let n): return pt ? "Ok, mudando a tarefa \(n)." : "Okay, changing task \(n)."
        case .stopped(let n): return pt ? "Parei a tarefa \(n)." : "Stopped task \(n)."
        case .stoppedAll: return pt ? "Parei tudo." : "Stopped everything."
        case .tooMany(let max): return pt ? "Já tenho \(max) tarefas em andamento. Cancele uma ou espere." : "I already have \(max) tasks running. Cancel one or wait."
        case .nothingRunning: return pt ? "Não tenho nada em andamento." : "Nothing is running."
        case .taskStatus(let n, let title, let doing, let running):
            if running { return pt ? "Tarefa \(n), \(title): \(doing)." : "Task \(n), \(title): \(doing)." }
            return pt ? "Tarefa \(n), \(title), já terminou." : "Task \(n), \(title), is finished."
        case .needsApproval(let n, let what): return pt ? "A tarefa \(n) quer aprovação para: \(what). Diga sim ou não." : "Task \(n) needs approval to: \(what). Say yes or no."
        case .done(let n, let answer): return pt ? "Tarefa \(n) pronta. \(answer)" : "Task \(n) is done. \(answer)"
        case .failed(let n): return pt ? "A tarefa \(n) falhou." : "Task \(n) failed."
        case .progress(let n, let doing): return pt ? "Tarefa \(n) ainda em andamento: \(doing)." : "Task \(n) is still going: \(doing)."
        case .approved: return pt ? "Feito." : "Done."
        case .denied: return pt ? "Negado." : "Denied."
        case .sensitive: return pt ? "Essa ação é sensível. Aprove na tela." : "That action is sensitive. Approve it on screen."
        }
    }
}
