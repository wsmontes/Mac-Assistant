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
    let routineRunner: RoutineRunner
    private var timer: Timer?
    private var lastSync = Date()

    init(agent: AgentSession) {
        voice = VoiceController(agent: agent, config: config)
        let settings = config
        let usage = AppModel.usage
        let routineSession = AgentSession(policy: AgentSettings.policy(), configProvider: AgentSettings.launchConfig)
        routineSession.onPerceptionSignal = { PerceptionService.shared.handle($0) }
        routineSession.onActivity = { AppModel.activity.append($0) }
        routineSession.onSave = { AppModel.history.save($0) }
        routineSession.onSpend = { usage.addSpend($0) }
        let overLimit = { usage.limitReached(settings.int("spend.dailyLimit")) }
        routineSession.overSpendLimit = overLimit
        agent.overSpendLimit = overLimit
        routineRunner = RoutineRunner(session: routineSession, store: routines, usage: usage, config: config)
        tasks = TaskCenter(
            makeWorker: {
                let session = AgentSession(policy: AgentSettings.policy(), configProvider: AgentSettings.launchConfig)
                session.onSpend = { usage.addSpend($0) }
                session.overSpendLimit = overLimit
                session.recall = { Mind.shared.recall($0, $1) }
                return session
            },
            progressSeconds: { settings.int("voice.progressSeconds") },
            conductorModel: { settings.string("voice.conductorModel") },
            overSpendLimit: overLimit
        )
        agent.recall = { Mind.shared.recall($0, $1) }
        tasks.conductor.onSpend = { usage.addSpend($0) }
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
        routineRunner.onResult = { [weak self] routine, answer, conversation in
            Notifier.post(id: UUID(), heading: routine.title, body: String(answer.prefix(200)), open: "history:\(conversation.uuidString)")
            if self?.voice.isListening == true { self?.voice.say(answer) }
        }
        routineRunner.onGivenUp = {
            Notifier.post(id: UUID(), heading: $0.title, body: String(localized: "This routine failed \(Routine.maximumAttempts) times in a row, so I skipped it this time."), open: "routines")
        }
        StageController.shared.onSay = { [weak agent] text in agent?.send(text) }
        StageController.shared.speak = { [weak voice] text in voice?.say(text) }
    }

    func start() {
        if let issue = tasks.taskStorageError {
            Notifier.post(id: UUID(), heading: String(localized: "Task history unavailable"), body: issue)
        }
        tasks.activate()
        Mind.shared.start()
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
        Mind.shared.tick()
        voice.keepSessionOpen(whileWorking: tasks.hasActive)
        let remote = config.string("sync.remote")
        if config.bool("sync.auto"), !remote.isEmpty, Date().timeIntervalSince(lastSync) > 900 {
            lastSync = Date()
            Task.detached { let sync = StateSync(); Log.attempt(.sync, "Sync with GitHub") { try sync.setup(remote: remote); _ = try sync.sync() } }
        }
        routineRunner.tick()
        keepAwake(AgentSettings.policy().mode == .unsupervised && runningCount > 0)
    }

    /// Everything at work right now: the chat, the tasks and a routine.
    var runningCount: Int { (AppModel.agent.isBusy ? 1 : 0) + tasks.tasks.filter(\.isActive).count + (routineRunner.isRunning ? 1 : 0) }

    func stopEverything() {
        AppModel.agent.cancel()
        tasks.stopAll()
        routineRunner.stop()
        voice.silence()
    }

    private var awake: NSObjectProtocol?

    /// Long unsupervised work would stop when the Mac falls asleep by itself. The screen may still turn off, and closing the lid still sleeps.
    private func keepAwake(_ on: Bool) {
        if on, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Mac Assistant is working unsupervised")
        } else if !on, let activity = awake {
            ProcessInfo.processInfo.endActivity(activity)
            awake = nil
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
            Mind.shared.refresh()
            if let material = value("material"), MaterialWindows.shared.show(material, like: scene) { return true }
            StageController.shared.show(scene)
            return true
        case "material":
            Mind.shared.refresh()
            if let id = value("id") { MaterialWindows.shared.show(id) }
            return true
        case "export-material":
            guard let id = value("id"), let token = value("reply") else { return true }
            Task {
                Mind.shared.refresh()
                let answer: JSONValue
                do { answer = ["path": .string(try await MaterialActions.export(id, format: value("format") ?? "", folder: value("folder") ?? "").path)] }
                catch { answer = ["error": .string(error.localizedDescription)] }
                AppReply.write(answer, token: token)
            }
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
