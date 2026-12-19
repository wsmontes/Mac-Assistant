import AppKit
import AssistantCore
import AVFoundation
import Observation

/// What goes on behind the conversation: the library of materials, the layers of memory, the monitors that look after everything,
/// what the assistant knows about itself, and what it suggests.
@MainActor @Observable
final class Mind {
    static let shared = Mind()

    @ObservationIgnored let materials: MaterialStore?
    @ObservationIgnored let knowledge: KnowledgeStore?
    private(set) var library: [Material] = []
    private(set) var reports: [MonitorReport] = []
    private(set) var suggestions: [Suggestion] = []
    private(set) var thinking = false

    @ObservationIgnored private let config = ConfigStore()
    @ObservationIgnored private let record = ToolRecord()
    @ObservationIgnored private var board: MonitorBoard?
    @ObservationIgnored private var lastLook = Date.distantPast
    @ObservationIgnored private var stamp: Date?
    private static let defaults = UserDefaults.standard

    private init() {
        materials = Log.attempt(.storage, "Open the materials") { try MaterialStore() }
        knowledge = Log.attempt(.memory, "Open the knowledge") { try KnowledgeStore() }
        refresh()
        suggestions = saved.list
    }

    var findings: [Finding] { reports.flatMap(\.findings).sorted { rank($0) > rank($1) } }
    private func rank(_ finding: Finding) -> Int { ["note": 0, "warning": 1, "problem": 2][finding.severity.rawValue] ?? 0 }
    func material(_ id: String) -> Material? { library.first { $0.id == id } ?? materials?.material(id) }

    func refresh() {
        let latest = materials?.all() ?? []
        if latest != library { library = latest }
    }

    // MARK: Looking after things

    func start() {
        let board = MonitorBoard { [weak self] reports, new in Task { @MainActor in self?.heard(reports, new) } }
        self.board = board
        let (store, knowledge, record, history) = (materials, knowledge, record, AppModel.history.store)
        let work = AgentSettings.fallbackFolder
        let support = work.deletingLastPathComponent()
        let workshop = ToolWorkshop(store: ExtensionStore())
        let monitors: [Monitor] = [
            Monitor(id: "engine", name: String(localized: "Engine and account"), every: 300) { await Self.engine() },
            Monitor(id: "tasks", name: String(localized: "Tasks under way"), every: 60) { await Self.tasks() },
            Monitor(id: "materials", name: String(localized: "Materials"), every: 600, timeout: 300) {
                guard let store else { throw MaterialError(String(localized: "The Materials library could not be opened.")) }
                return Checks.materials(store, workFolder: work)
            },
            Monitor(id: "memory", name: String(localized: "Memory"), every: 600, timeout: 300) { [weak self] in
                guard let knowledge else { throw MaterialError(String(localized: "The memory could not be opened.")) }
                let librarian = Librarian(knowledge: knowledge)
                librarian.file(history: history, materials: store)
                let learned = await self?.learn(librarian) ?? 0
                let counts = knowledge.counts()
                return .init(String(localized: "\(counts.notes) facts in \(counts.topics) topics, \(counts.sources) texts in the archive") + (learned > 0 ? ". " + String(localized: "Learned \(learned) new") : ""))
            },
            Monitor(id: "tools", name: String(localized: "Tools it made"), every: 3600, timeout: 600) { await Checks.tools(workshop, record: record, knowledge: knowledge) },
            Monitor(id: "routines", name: String(localized: "Routines"), every: 600) { Checks.routines(RoutineStore().all()) },
            Monitor(id: "storage", name: String(localized: "Data and disk"), every: 21_600, timeout: 120) {
                Checks.storage(databases: ["Memory.sqlite", "History.sqlite", "Knowledge.sqlite", "Tasks.sqlite", "Materials/Materials.sqlite"].map { support.appendingPathComponent($0) })
            },
        ]
        bringOldScenes()
        Task { for monitor in monitors { await board.register(monitor) }; await board.tick(); reports = await board.all() }
    }

    /// Every few seconds, from the app's own clock. Cheap.
    func tick() {
        if let file = materials?.support.appendingPathComponent("Materials.sqlite-wal"), let changed = try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, changed != stamp {
            stamp = changed
            refresh()
        }
        guard Date().timeIntervalSince(lastLook) > 20 else { return }
        lastLook = Date()
        refresh()
        Log.attempt(.monitors, "Describe itself") { try portrait().save() }
        Task { await board?.tick() }
    }

    func checkNow() async {
        await board?.runAll()
        reports = await board?.all() ?? []
    }

    private func heard(_ reports: [MonitorReport], _ new: [Finding]) {
        self.reports = reports
        for finding in new where finding.severity == .problem {
            Notifier.post(id: UUID(), heading: finding.title, body: finding.detail, open: "monitors")
        }
        // It may mend its own tools when the user lets it work alone. Nothing else is repaired without being asked.
        guard AgentSettings.policy().mode == .unsupervised, config.bool("monitors.repair"), !AppModel.usage.limitReached(config.int("spend.dailyLimit")) else { return }
        let day = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        var done = (Self.defaults.array(forKey: "selfRepairs") as? [String] ?? []).filter { $0.hasPrefix("\(day) ") }
        for finding in new where finding.id.hasPrefix("tools:") {
            guard let repair = finding.repair, done.count < 2, !done.contains("\(day) \(finding.id)") else { continue }
            done.append("\(day) \(finding.id)")
            _ = AppModel.companion.tasks.start(repair)
        }
        Self.defaults.set(done, forKey: "selfRepairs")
    }

    private static func engine() -> Monitor.Result {
        var findings: [Finding] = []
        if AgentSettings.ompURL == nil { findings.append(Finding("engine:missing", .problem, title: String(localized: "The engine (OMP) is missing"), detail: String(localized: "Installing Mac Assistant again brings it back."))) }
        else if !AgentSettings.hasAccount { findings.append(Finding("engine:account", .problem, title: String(localized: "No account for the model"), detail: String(localized: "Add a key in Settings."))) }
        if case .failed(let message) = AppModel.agent.connectionState { findings.append(Finding("engine:failed", .warning, title: String(localized: "The engine stopped"), detail: message)) }
        return .init(findings.isEmpty ? String(localized: "Ready") : findings[0].title, findings)
    }

    private static func tasks() -> Monitor.Result {
        let tasks = AppModel.companion.tasks.tasks
        var findings: [Finding] = []
        for task in tasks {
            let minutes = Int(task.session.silence / 60)
            if minutes >= 10 { findings.append(Finding("tasks:silent:\(task.number)", .warning, title: String(localized: "“\(task.title)” has been silent for a while"), detail: String(localized: "No sign of progress for \(minutes) minutes. It may be stuck."))) }
        }
        let active = tasks.filter(\.isActive).count
        return .init(active == 0 ? String(localized: "Nothing running") : String(localized: "\(active) running or waiting"), findings)
    }

    /// Pages shown before there was a library.
    private func bringOldScenes() {
        guard let materials, !Self.defaults.bool(forKey: "stageBroughtToMaterials") else { return }
        for scene in StageStore().recent(limit: 50).reversed() where scene.seconds == 0 && scene.html.count > 1500 {
            Log.attempt(.storage, "Bring an earlier page") { try materials.keep(page: scene.html, title: scene.title, width: scene.width, height: scene.height) }
        }
        Self.defaults.set(true, forKey: "stageBroughtToMaterials")
        refresh()
    }

    // MARK: Learning

    var model: OneShotModel? {
        guard let omp = AgentSettings.ompURL, AgentSettings.hasAccount else { return nil }
        let chosen = Self.defaults.string(forKey: DefaultsKey.agentModel)
        return OMPOneShot(executable: omp, model: (chosen?.isEmpty ?? true) ? nil : chosen, environment: AgentSettings.keyEnvironment)
    }

    private var mayThink: Bool { AppModel.companion.runningCount == 0 && !AppModel.usage.limitReached(config.int("spend.dailyLimit")) }

    private func learn(_ librarian: Librarian, force: Bool = false) async -> Int {
        guard let history = AppModel.history.store, let model else { return 0 }
        let last = Self.defaults.object(forKey: "learnedAt") as? Date ?? .distantPast
        guard force || (config.bool("memory.learn") && mayThink && Date().timeIntervalSince(last) > 6 * 3600) else { return 0 }
        guard librarian.pending(history: history).conversations > 0 else { return 0 }
        Self.defaults.set(Date(), forKey: "learnedAt")
        do { return try await librarian.learn(from: history, model: model) } catch {
            Log.error(.memory, "Learn from conversations: \(error.localizedDescription)")
            return 0
        }
    }

    func learnNow() async -> Int {
        guard let knowledge else { return 0 }
        let librarian = Librarian(knowledge: knowledge)
        librarian.file(history: AppModel.history.store, materials: materials)
        return await learn(librarian, force: true)
    }

    /// Pointers for one message, when the user wants them.
    func recall(_ text: String, _ seen: Set<String>) -> (text: String, refs: [String]) {
        guard config.bool("memory.recall"), let knowledge else { return ("", []) }
        return knowledge.reminder(for: text, excluding: seen)
    }

    // MARK: Itself

    func portrait() -> SelfPortrait {
        let policy = AgentSettings.policy(), tasks = AppModel.companion.tasks.tasks
        var me = SelfPortrait()
        me.version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        me.mode = policy.mode.rawValue
        me.modeMeaning = AgentPrompts.mode(policy).components(separatedBy: ". ").prefix(2).joined(separator: ". ")
        me.model = AppModel.agent.currentModel
        me.runningNow = (AppModel.agent.isBusy ? ["Chat: \(AppModel.agent.activity)"] : []) + tasks.filter(\.isActive).map { "Task \($0.number), \($0.title): \($0.line)" }
        me.waitingForUser = (AppModel.agent.pendingApprovals + tasks.flatMap(\.session.pendingApprovals)).map(\.text)
        me.spentToday = AppModel.usage.day().spend
        me.spendingLimit = config.int("spend.dailyLimit")
        me.lackingPermissions = [(CGPreflightScreenCaptureAccess(), "Screen Recording"), (AXIsProcessTrusted(), "Accessibility"),
                                 (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "Microphone")].filter { !$0.0 }.map(\.1)
        me.recentFailures = AppModel.activity.recent(limit: 200, since: Date().addingTimeInterval(-86_400)).filter { !$0.ok && $0.kind == .action }.prefix(6)
            .map { "\($0.time.formatted(.iso8601)) \($0.text.prefix(120)): \($0.detail?.prefix(160) ?? "")" }
        return me
    }

    func brief() -> String { portrait().brief(findings: findings, madeTools: ToolWorkshop(store: AppModel.extensions.store).made().count) }

    // MARK: Suggestions

    private struct Saved: Codable { var list: [Suggestion] = []; var made = Date.distantPast; var dismissed: [String] = [] }
    private var saved: Saved {
        get { Self.defaults.data(forKey: "suggestions").flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved() }
        set { Self.defaults.set(try? JSONEncoder().encode(newValue), forKey: "suggestions") }
    }

    /// nil until the user has decided whether file names may be used.
    var folderNames: [String]? {
        let value = config.string("home.folders")
        return value == "ask" ? nil : value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { ["Documents", "Desktop", "Downloads"].contains($0) }
    }
    func setFolders(_ names: [String]) {
        Log.attempt(.storage, "Save the folders") { try config.set("home.folders", .string(names.joined(separator: ","))) }
        Task { await suggest(force: true) }
    }

    func dismiss(_ suggestion: Suggestion) {
        suggestions.removeAll { $0 == suggestion }
        var state = saved
        state.list = suggestions
        state.dismissed = Array((state.dismissed + [suggestion.title]).suffix(40))
        saved = state
    }

    func suggest(force: Bool = false) async {
        guard config.bool("home.suggestions"), !thinking else { if !config.bool("home.suggestions") { suggestions = [] }; return }
        let state = saved
        guard force || Date().timeIntervalSince(state.made) > 4 * 3600 || suggestions.isEmpty && Date().timeIntervalSince(state.made) > 600 else { return }
        thinking = true
        defer { thinking = false }
        var ground = SuggestionGround()
        ground.language = Locale.preferredLanguages.first ?? "en"
        ground.briefing = knowledge?.briefing() ?? ""
        ground.conversations = (AppModel.history.store?.conversations(limit: 30) ?? []).filter { $0.kind != .routine }.map { ($0.title, $0.updated) }
        ground.unfinished = AppModel.companion.tasks.tasks.filter(\.canContinue).map(\.title)
        ground.materials = library.prefix(12).map { ($0.id, $0.title, $0.updated) }
        ground.routines = AppModel.companion.routines.all().filter(\.enabled).map { "\($0.title) (\($0.schedule.summary))" }
        ground.dismissed = state.dismissed
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = (folderNames ?? []).map { home.appendingPathComponent($0) }
        if !folders.isEmpty { ground.files = await Task.detached { FileGlimpse.look(in: folders) }.value }
        if suggestions.isEmpty { suggestions = SuggestionMaker.plain(ground) }
        var list: [Suggestion]?
        if ground.knowsSomething, !AppModel.usage.limitReached(config.int("spend.dailyLimit")), let model { list = await SuggestionMaker.ask(model, ground) }
        if let list { suggestions = list.isEmpty ? SuggestionMaker.plain(ground) : list }
        // What was waved away while the model was thinking stays away.
        var now = saved
        suggestions.removeAll { now.dismissed.contains($0.title) }
        now.list = suggestions
        now.made = Date()
        saved = now
    }
}
