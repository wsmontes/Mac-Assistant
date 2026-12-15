import AppKit
import Foundation
import AssistantCore

/// Ties together what makes the assistant feel present: voice, routines, memory and the settings the assistant can edit.
@MainActor
final class Companion {
    let config = ConfigStore()
    let routines = RoutineStore()
    let voice: VoiceController
    let tasks: TaskCenter
    private let bridge: AgentBridge
    private let panel: SessionPanelController
    private var orbTimer: Timer?
    private let agent: AgentSession
    private var pending: [Routine] = []
    private var currentRoutine: Routine?
    private var timer: Timer?
    private var lastSync = Date()
    private var runsToday = 0
    private var runsDay = Calendar.current.startOfDay(for: Date())

    init(agent: AgentSession) {
        self.agent = agent
        voice = VoiceController(agent: agent, config: config)
        let settings = config
        tasks = TaskCenter(
            makeWorker: { AgentSession(policy: AgentSettings.policy(), configProvider: AgentSettings.launchConfig) },
            progressSeconds: { settings.int("voice.progressSeconds") },
            conductorModel: { settings.string("voice.conductorModel") }
        )
        voice.tasks = tasks
        panel = SessionPanelController(voice: voice, tasks: tasks)
        bridge = AgentBridge(tasks: tasks, voice: voice)
        tasks.announce = { [weak voice] in voice?.announce($0) }
        tasks.stopSpeaking = { [weak voice] in voice?.silence() }
        tasks.endSession = { [weak voice] in voice?.endSession() }
        tasks.turnListeningOff = { [weak self] in
            try? self?.config.set("voice.enabled", .bool(false))
            // Let the confirmation finish before the microphone closes.
            Task { @MainActor in try? await Task.sleep(nanoseconds: 4_000_000_000); self?.voice.syncWithConfig() }
        }
        agent.onTurnFinished = { [weak self] answer in self?.turnFinished(answer) }
        StageController.shared.onSay = { [weak agent] text in agent?.send(text) }
        StageController.shared.speak = { [weak voice] text in voice?.say(text) }
    }

    func start() {
        if let issue = tasks.taskStorageError {
            Notifier.post(id: UUID(), heading: "Task history unavailable", body: issue)
        }
        tasks.activate()
        Task { await bridge.start() }
        // Cheap local checks every few seconds. The model is only called when a routine is due or the user speaks.
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // The orb follows voice state closely; this check is local and costs nothing.
        orbTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.panel.update() }
        }
        tick()
    }

    private func tick() {
        voice.syncWithConfig()
        tasks.tick()
        voice.keepSessionOpen(whileWorking: tasks.hasActive)
        let remote = config.string("sync.remote")
        if config.bool("sync.auto"), !remote.isEmpty, Date().timeIntervalSince(lastSync) > 900 {
            lastSync = Date()
            Task.detached { let sync = StateSync(); try? sync.setup(remote: remote); _ = try? sync.sync() }
        }
        let now = Date()
        if !Calendar.current.isDate(now, inSameDayAs: runsDay) { runsDay = Calendar.current.startOfDay(for: now); runsToday = 0 }
        guard config.bool("initiative.routinesEnabled"),
              !QuietHours.contains(now, spec: config.string("initiative.quietHours")) else { return }
        pending += routines.claimDue(now: now)
        guard !agent.isBusy, currentRoutine == nil, let next = pending.first else { return }
        pending.removeFirst()
        guard runsToday < config.int("initiative.dailyRunBudget") else { return }
        runsToday += 1
        currentRoutine = next
        agent.isUnattended = true
        agent.send("[routine] \(next.title): \(next.prompt)")
    }

    private func turnFinished(_ answer: String) {
        agent.isUnattended = false
        if let routine = currentRoutine {
            currentRoutine = nil
            let text = answer.trimmingCharacters(in: CharacterSet(charactersIn: ". \n")).lowercased()
            if !answer.isEmpty, text != "quiet" {
                Notifier.post(id: UUID(), heading: routine.title, body: String(answer.prefix(200)))
                if voice.isListening { voice.say(answer) }
            }
        }
    }

    func handle(_ url: URL) -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        switch url.host {
        case "speak":
            voice.say(value("text") ?? "")
            return true
        case "present":
            guard let id = value("id"), let scene = StageStore().load(id) else { return true }
            StageController.shared.show(scene)
            return true
        case "hear":
            // Developer aid: put a sentence to the voice assistant as if it had been spoken. Only while voice debugging is on.
            guard UserDefaults.standard.bool(forKey: "voiceDebug"), let text = value("text") else { return true }
            voice.simulate(text)
            return true
        case "notify":
            Notifier.post(id: UUID(), heading: value("title") ?? "Mac Assistant", body: value("body") ?? "")
            return true
        default:
            return false
        }
    }
}
