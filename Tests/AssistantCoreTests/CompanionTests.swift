import XCTest
@testable import AssistantCore

final class CompanionTests: XCTestCase {
    private func tempFile(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
    }

    // MARK: Memory

    func testMemoryRememberSearchForgetAndDigest() throws {
        let store = MemoryStore(file: tempFile("m.json"))
        let a = try store.remember("Minha filha se chama Luísa", tags: ["família"])
        try store.remember("Prefiro respostas curtas")
        XCTAssertEqual(try store.remember("prefiro respostas curtas").id, store.all()[1].id, "duplicates are merged")
        XCTAssertEqual(store.all().count, 2)
        XCTAssertEqual(store.search("quem é a luisa?").first?.id, a.id, "accent-insensitive search")
        XCTAssertTrue(store.digest().contains("- Prefiro respostas curtas"))
        XCTAssertTrue(store.digest(maxCharacters: 10).isEmpty)
        XCTAssertTrue(try store.forget(id: a.id))
        XCTAssertEqual(store.all().count, 1)
    }

    // MARK: Routines

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
    private func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    func testDailyScheduleHonoursWeekdays() {
        // 2025-01-06 is a Monday (weekday 2). Only Wednesdays (4) at 09:30.
        let schedule = Schedule.daily(hour: 9, minute: 30, weekdays: [4])
        XCTAssertEqual(schedule.next(after: date("2025-01-06T10:00:00Z"), calendar: calendar), date("2025-01-08T09:30:00Z"))
        XCTAssertEqual(Schedule.daily(hour: 9, minute: 30).next(after: date("2025-01-06T08:00:00Z"), calendar: calendar), date("2025-01-06T09:30:00Z"))
    }

    func testOnceAndEverySchedules() {
        let now = date("2025-01-06T10:00:00Z")
        XCTAssertNil(Schedule.once(at: now.addingTimeInterval(-1)).next(after: now))
        XCTAssertEqual(Schedule.every(minutes: 15).next(after: now), now.addingTimeInterval(900))
        XCTAssertNil(Schedule.every(minutes: 0).next(after: now))
    }

    func testARoutineRunsOncePerOccurrence() throws {
        let store = RoutineStore(file: tempFile("r.json"))
        let start = date("2025-01-06T10:00:00Z")
        let every = try store.add(title: "Check", prompt: "p", schedule: .every(minutes: 10), now: start)
        let once = try store.add(title: "Call", prompt: "q", schedule: .once(at: start.addingTimeInterval(60)), now: start)
        func run(at now: Date) throws -> String? {
            guard let next = store.nextDue(now: now) else { return nil }
            XCTAssertTrue(try store.begin(id: next.id, now: now))
            try store.finish(id: next.id, now: now)
            return next.id
        }
        XCTAssertNil(try run(at: start.addingTimeInterval(30)))
        XCTAssertEqual(try run(at: start.addingTimeInterval(120)), once.id)
        XCTAssertNil(try run(at: start.addingTimeInterval(130)), "one-time routine does not repeat")
        // The Mac slept for hours: the interval routine runs once, not once per missed slot.
        XCTAssertEqual(try run(at: start.addingTimeInterval(5 * 3600)), every.id)
        XCTAssertNil(try run(at: start.addingTimeInterval(5 * 3600 + 60)))
        XCTAssertThrowsError(try store.add(title: "x", prompt: "y", schedule: .once(at: start.addingTimeInterval(-5)), now: start))
    }

    func testARoutineCutShortIsTriedAgainAndGivenUpInTheEnd() throws {
        let file = tempFile("r2.json")
        let start = date("2025-01-06T10:00:00Z")
        let reminder = try RoutineStore(file: file).add(title: "Call", prompt: "q", schedule: .once(at: start.addingTimeInterval(60)), now: start)
        var now = start.addingTimeInterval(61)
        for _ in 0..<Routine.maximumAttempts {
            // A new store each time, as after a restart.
            let store = RoutineStore(file: file)
            XCTAssertEqual(store.nextDue(now: now)?.id, reminder.id)
            XCTAssertTrue(try store.begin(id: reminder.id, now: now))
            XCTAssertNil(store.nextDue(now: now.addingTimeInterval(10)), "waits before trying again")
            now += 400
        }
        let store = RoutineStore(file: file)
        XCTAssertEqual(store.nextDue(now: now)?.id, reminder.id)
        XCTAssertFalse(try store.begin(id: reminder.id, now: now), "does not go on forever")
        XCTAssertNil(store.nextDue(now: now.addingTimeInterval(9999)))
    }

    func testUsageSurvivesRestartsAndStartsOverEachDay() {
        let file = tempFile("usage.json")
        let day = date("2025-01-06T10:00:00Z")
        UsageLog(file: file).addRun(now: day)
        UsageLog(file: file).addSpend(0.25, now: day)
        UsageLog(file: file).addSpend(0.5, now: day)
        let log = UsageLog(file: file)
        XCTAssertEqual(log.day(day).runs, 1)
        XCTAssertEqual(log.day(day).spend, 0.75, accuracy: 0.0001)
        XCTAssertEqual(log.day(day.addingTimeInterval(2 * 86_400)).runs, 0)
        XCTAssertFalse(log.limitReached(0, now: day), "0 means no limit")
        XCTAssertFalse(log.limitReached(1, now: day))
        log.addSpend(0.3, now: day)
        XCTAssertTrue(log.limitReached(1, now: day))
    }

    // MARK: Voice

    func testWakeWord() {
        let m = WakeWordMatcher(phrases: WakeWordMatcher.defaultPhrases)
        XCTAssertEqual(m.match("Hey Mac"), .wake)
        XCTAssertEqual(m.match("Ei, Mac! Que horas são?"), .command("Que horas são?"))
        XCTAssertEqual(m.match("Assistente, resuma o áudio da Pátria"), .command("resuma o áudio da Pátria"))
        XCTAssertEqual(m.match("o assistente disse que sim"), .ignored)
        XCTAssertEqual(m.match("assistentes são úteis"), .ignored)
        XCTAssertEqual(m.match(""), .ignored)
        XCTAssertTrue(WakeWordMatcher.isStop("Pára!"))
        XCTAssertFalse(WakeWordMatcher.isStop("para casa"))
    }

    func testSpeechGateSegmentsUtterances() {
        var gate = SpeechGate(threshold: 0.1, minimumSpeech: 0.3, endSilence: 0.5)
        var events: [SpeechGate.Event] = []
        let levels: [Float] = [0, 0, 0.5, 0.5, 0.5, 0, 0.5, 0, 0, 0, 0, 0, 0, 0, 0.5, 0, 0, 0, 0, 0, 0]
        for level in levels { if let e = gate.feed(level: level, seconds: 0.1) { events.append(e) } }
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0], .speechStarted)
        guard case .speechEnded(let d) = events[1] else { return XCTFail("\(events)") }
        XCTAssertEqual(d, 0.5, accuracy: 0.001)
        XCTAssertEqual(events[2], .speechStarted)
        XCTAssertEqual(events[3], .discarded, "a click is not speech")
    }

    func testQuietHoursAndConfig() throws {
        let c = calendar
        XCTAssertTrue(QuietHours.contains(date("2025-01-06T23:30:00Z"), spec: "22:00-07:00", calendar: c))
        XCTAssertTrue(QuietHours.contains(date("2025-01-06T06:59:00Z"), spec: "22:00-07:00", calendar: c))
        XCTAssertFalse(QuietHours.contains(date("2025-01-06T12:00:00Z"), spec: "22:00-07:00", calendar: c))
        XCTAssertFalse(QuietHours.contains(date("2025-01-06T12:00:00Z"), spec: "", calendar: c))

        let store = ConfigStore(file: tempFile("c.json"))
        XCTAssertEqual(store.bool("voice.speakReplies"), true, "defaults apply")
        try store.set("voice.enabled", true)
        XCTAssertTrue(store.bool("voice.enabled"))
        XCTAssertThrowsError(try store.set("voice.enabled", "yes"))
        XCTAssertThrowsError(try store.set("voice.sensitivity", "loud"))
        XCTAssertThrowsError(try store.set("nope.key", 1))
        try store.set("custom.pomodoro.minutes", 25)
        XCTAssertEqual(store.get("custom.pomodoro.minutes")?.int, 25)
        try store.set("voice.enabled", .null)
        XCTAssertFalse(store.bool("voice.enabled"), "null restores the default")

        try store.set("agents.gemini", ["executable": "gemini", "arguments": ["-p", "{prompt}"]])
        XCTAssertThrowsError(try store.set("agents.bad", ["executable": "x", "arguments": ["no placeholder"]]))
        let ids = ExternalAgents.profiles(config: store).map(\.id)
        XCTAssertEqual(ids, ["claude", "codex", "gemini", "omp"])
    }

    func testExternalAgentRunsWithoutShell() async throws {
        let profile = AgentProfile(id: "echo", name: "Echo", executable: "/bin/echo", arguments: ["{prompt}"], configFiles: [], enabled: true, timeoutSeconds: 10)
        let out = try await ExternalAgents.ask(profile, prompt: "hello; touch /tmp/should-not-exist $(id)", directory: nil)
        XCTAssertEqual(out, "hello; touch /tmp/should-not-exist $(id)")
    }
}

final class StateSyncTests: XCTestCase {
    func testTwoMachinesShareStateThroughARemote() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString)")
        let remote = base.appendingPathComponent("remote.git")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try StateSync.run("git", ["init", "--bare", "-b", "main", remote.path], in: base)

        func machine(_ name: String) throws -> StateSync {
            let support = base.appendingPathComponent(name)
            try fm.createDirectory(at: support, withIntermediateDirectories: true)
            let sync = StateSync(support: support)
            try sync.setup(remote: remote.path)
            return sync
        }
        // A bare local path has no "://", so setup treats it as owner/name; clone directly instead.
        func clone(_ name: String) throws -> StateSync {
            let support = base.appendingPathComponent(name)
            try fm.createDirectory(at: support, withIntermediateDirectories: true)
            let sync = StateSync(support: support)
            try StateSync.run("git", ["clone", remote.path, sync.copy.path], in: support)
            return sync
        }
        _ = machine
        let a = try clone("a"), b = try clone("b")
        try Data("{\"voice\":{\"enabled\":true}}".utf8).write(to: a.support.appendingPathComponent("Config.json"))
        let ext = a.support.appendingPathComponent("Extensions/notes")
        try fm.createDirectory(at: ext.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: ext.appendingPathComponent("manifest.json"))
        try Data("secret history".utf8).write(to: ext.appendingPathComponent(".git/HEAD"))

        _ = try a.sync()
        let report = try b.sync()
        XCTAssertTrue(report.changed.contains("Config.json"))
        XCTAssertEqual(try String(contentsOf: b.support.appendingPathComponent("Config.json")), "{\"voice\":{\"enabled\":true}}")
        XCTAssertTrue(fm.fileExists(atPath: b.support.appendingPathComponent("Extensions/notes/manifest.json").path))
        XCTAssertFalse(fm.fileExists(atPath: b.copy.appendingPathComponent("extensions/notes/.git").path), "extension git history is not copied")
        XCTAssertEqual(try b.sync().changed, [], "second sync has nothing to apply")
    }
}

final class StageStoreTests: XCTestCase {
    func testSaveLoadValidateAndPrune() throws {
        let store = StageStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("stage-\(UUID().uuidString)"))
        let scene = try store.save(title: "Plan", html: "<h1>Hi</h1>", width: 5000, sound: "Glass")
        XCTAssertEqual(store.load(scene.id), scene)
        XCTAssertEqual(scene.width, 1600, "size is clamped")
        XCTAssertNil(store.load("../etc/passwd"))
        XCTAssertThrowsError(try store.save(title: "x", html: ""))
        XCTAssertThrowsError(try store.save(title: "x", html: "<p>", sound: "Airhorn"))
        for i in 0..<55 { _ = try store.save(title: "\(i)", html: "<p>\(i)</p>") }
        XCTAssertEqual(store.recent(limit: 100).count, 50, "old scenes are pruned")
    }
}
