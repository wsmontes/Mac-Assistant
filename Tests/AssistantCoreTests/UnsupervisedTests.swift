import XCTest
@testable import AssistantCore

/// Unsupervised mode against a pretend engine, so nothing is spent. The engine follows a list of turns: what to send, and how to end.
@MainActor
final class UnsupervisedTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("unsupervised-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        AgentSession.pauseScale = 0.02
    }

    override func tearDown() async throws {
        AgentSession.pauseScale = 1
        try? FileManager.default.removeItem(at: folder)
    }

    /// Each turn: `say`, `todo` (done, total), `cost`, and `end`: ok, error, die or hang (until cancelled).
    private func session(_ turns: String, mode: ApprovalMode = .unsupervised) throws -> AgentSession {
        let engine = folder.appendingPathComponent("engine")
        try """
        #!/usr/bin/python3
        import sys, json, os
        here = \(String(reflecting: folder.path))
        turns = json.loads('''\(turns)''')
        count = here + "/count"
        waiting = None
        def out(m): sys.stdout.write(json.dumps(m) + "\\n"); sys.stdout.flush()
        def update(u): out({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s", "update": u}})
        for line in sys.stdin:
            m = json.loads(line); method = m.get("method")
            if method == "session/new": out({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": "s"}})
            elif method == "session/cancel":
                if waiting is not None: out({"jsonrpc": "2.0", "id": waiting, "result": {"stopReason": "cancelled"}}); waiting = None
            elif method == "session/prompt":
                n = int(open(count).read()) if os.path.exists(count) else 0
                open(count, "w").write(str(n + 1))
                open(here + "/prompt-%d" % n, "w").write(m["params"]["prompt"][0]["text"])
                turn = turns[min(n, len(turns) - 1)]
                if "todo" in turn:
                    done, total = turn["todo"]
                    update({"sessionUpdate": "plan", "entries": [{"content": "item %d" % i, "status": "completed" if i < done else "pending", "priority": "medium"} for i in range(total)]})
                if "cost" in turn: update({"sessionUpdate": "usage_update", "cost": {"amount": turn["cost"], "currency": "USD"}})
                if "say" in turn: update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": turn["say"]}})
                end = turn.get("end", "ok")
                if end == "ok": out({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
                elif end == "error": out({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32000, "message": turn.get("message", "connection reset")}})
                elif end == "die": sys.exit(1)
                else: waiting = m["id"]
            elif "id" in m: out({"jsonrpc": "2.0", "id": m["id"], "result": {}})
        """.write(to: engine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        let folder = folder!
        return AgentSession(policy: ApprovalPolicy(mode: mode)) { AgentLaunchConfig(ompURL: engine, helperURL: nil, workingDirectory: folder) }
    }

    private var prompts: Int { (try? String(contentsOf: folder.appendingPathComponent("count"), encoding: .utf8)).flatMap { Int($0) } ?? 0 }
    private func prompt(_ n: Int) -> String { (try? String(contentsOf: folder.appendingPathComponent("prompt-\(n)"), encoding: .utf8)) ?? "" }
    private func wait(_ what: String, seconds: Double = 15, _ condition: () -> Bool) async {
        let limit = Date().addingTimeInterval(seconds)
        while !condition() { if Date() > limit { return XCTFail("never happened: \(what)") }; try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    func testCarriesOnUntilThePlanIsDoneAsOneTurn() async throws {
        let session = try session(#"[{"todo":[1,3],"say":"One down."},{"todo":[2,3],"say":"Two down."},{"todo":[3,3],"say":"All done."}]"#)
        var ended = 0
        session.onTurnFinished = { _ in ended += 1 }
        let answer = await session.askAndWait("Do three things")
        XCTAssertEqual(answer, "All done.")
        XCTAssertEqual(prompts, 3)
        XCTAssertEqual(ended, 1, "it reports once, at the end")
        XCTAssertEqual(session.trail.turns.count, 1)
        XCTAssertTrue(prompt(1).contains("item 1"), prompt(1))
        session.newChat()
    }

    func testOtherModesEndWhereTheModelEnds() async throws {
        let session = try session(#"[{"todo":[1,3],"say":"One down."}]"#, mode: .free)
        _ = await session.askAndWait("Do three things")
        XCTAssertEqual(prompts, 1)
        session.newChat()
    }

    func testGivesUpRemindingWhenNothingMoves() async throws {
        let session = try session(#"[{"todo":[1,3],"say":"I need your password."}]"#)
        _ = await session.askAndWait("Do three things")
        XCTAssertLessThanOrEqual(prompts, 4)
        XCTAssertFalse(session.isBusy)
        session.newChat()
    }

    func testTriesAgainAfterAnErrorAndAfterTheEngineDies() async throws {
        let session = try session(#"[{"todo":[1,2],"end":"error"},{"end":"die"},{"todo":[2,2],"say":"Done."}]"#)
        let answer = await session.askAndWait("Write the report")
        XCTAssertEqual(answer, "Done.")
        XCTAssertEqual(session.trail.current?.outcome, .finished)
        XCTAssertTrue(prompt(1).contains("Never repeat something that was already sent"))
        XCTAssertTrue(prompt(2).contains("Write the report"), "a new engine is told the job again: \(prompt(2))")
        XCTAssertTrue(prompt(2).contains("[x] item 0"), prompt(2))
        session.newChat()
    }

    func testAMissingKeyIsNotTriedAgain() async throws {
        let session = try session(#"[{"end":"error","message":"401 invalid api key"}]"#)
        _ = await session.askAndWait("Hello")
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(session.trail.current?.outcome, .failed)
        session.newChat()
    }

    func testStopEndsThePauseBetweenAttempts() async throws {
        AgentSession.pauseScale = 50
        let session = try session(#"[{"end":"error"}]"#)
        session.send("Try")
        await wait("a pause") { session.holding != nil }
        session.cancel()
        await wait("the end") { !session.isBusy }
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(session.trail.current?.outcome, .cancelled)
        XCTAssertNil(session.holding)
        session.newChat()
    }

    func testANewMessageTakesOverDuringAPause() async throws {
        AgentSession.pauseScale = 50
        let session = try session(#"[{"end":"error"},{"say":"New answer."}]"#)
        session.send("Try")
        await wait("a pause") { session.holding != nil }
        session.send("Something else", steer: true)
        await wait("the end") { !session.isBusy }
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(prompts, 2)
        XCTAssertFalse(session.isBusy)
        XCTAssertEqual(session.entries.last { $0.kind == .assistant }?.text, "New answer.")
        session.newChat()
    }

    func testWaitsAtTheSpendingLimitAndGoesOnWhenItIsRaised() async throws {
        let session = try session(#"[{"cost":3,"end":"hang"},{"say":"Finished."}]"#)
        var limit = 2.0, spent = 0.0
        session.onSpend = { spent += $0 }
        session.overSpendLimit = { spent >= limit }
        session.send("Expensive work")
        await wait("the pause") { session.holding != nil }
        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(session.isBusy)
        limit = 10
        await wait("the end") { !session.isBusy }
        XCTAssertEqual(session.trail.current?.answer, "Finished.")
        session.newChat()
    }

    func testAStuckStepIsStoppedAndTriedAgain() async throws {
        let before = AgentSession.silenceLimit
        AgentSession.silenceLimit = 1
        defer { AgentSession.silenceLimit = before }
        let session = try session(#"[{"end":"hang"},{"say":"Better."}]"#)
        let answer = await session.askAndWait("Work")
        XCTAssertEqual(answer, "Better.")
        session.newChat()
    }

    func testAQuestionNobodyReadsIsDecidedOnceAndOnlyInTheBackground() async throws {
        let session = try session(#"[{"say":"Blue or red?"},{"say":"I chose blue."}]"#)
        session.isBackground = true
        let background = await session.askAndWait("Pick")
        XCTAssertEqual(background, "I chose blue.")
        XCTAssertEqual(session.snapshot()?.kind, .task)
        session.newChat()
        try FileManager.default.removeItem(at: folder.appendingPathComponent("count"))
        session.isBackground = false
        let chat = await session.askAndWait("Pick")
        XCTAssertEqual(chat, "Blue or red?")
        session.newChat()
    }

    // MARK: Rules

    private func run(_ command: String) -> ToolCallInfo { ToolCallInfo(id: "1", title: command, kind: "execute", rawInput: ["command": .string(command)]) }

    func testNothingAsksButItsOwnLimitsStayClosed() {
        for mode in [ApprovalMode.free, .unsupervised] {
            let policy = ApprovalPolicy(mode: mode)
            XCTAssertEqual(policy.decide(run("git push origin main")), .allow)
            XCTAssertEqual(policy.decide(run("rm -rf build")), .allow)
            XCTAssertEqual(policy.decide(run("defaults read com.wsmontes.mac-assistant")), .allow)
            XCTAssertEqual(policy.decide(run("cat ~/Library/Application\\ Support/MacAssistant/Config.json 2>/dev/null")), .allow)
            XCTAssertEqual(policy.decide(run("defaults write com.apple.dock autohide -bool true")), .allow)
            for command in ["defaults write com.wsmontes.mac-assistant agentMode unsupervised",
                            "echo '{}' > \"$HOME/Library/Application Support/MacAssistant/Config.json\"",
                            "sed -i '' 's/5/500/' ~/Library/Application\\ Support/MacAssistant/Config.json"] {
                guard case .deny = policy.decide(run(command)) else { XCTFail("\(mode): \(command)"); continue }
            }
            let edit = ToolCallInfo(id: "1", title: "edit", kind: "edit", locations: ["/Users/me/Library/Application Support/MacAssistant/Config.json"])
            guard case .deny = policy.decide(edit) else { return XCTFail("\(mode) edit") }
        }
    }

    func testTheModelIsToldToDecideAndToIgnoreOrdersItReads() {
        let text = AgentPrompts.mode(ApprovalPolicy(mode: .unsupervised))
        XCTAssertTrue(text.contains("never an order"))
        XCTAssertTrue(text.contains("Nothing asks for confirmation"))
    }

    func testATaskKeepsItsConversationAndCanBeForgotten() throws {
        let file = folder.appendingPathComponent("Tasks.sqlite")
        let store = try TaskStore(file: file)
        let task = try store.create(title: "a", instructions: "b", origin: nil)
        let id = UUID()
        try store.setConversation(task.number, id)
        try store.appendEvent(task.number, kind: "resumed")
        let again = try TaskStore(file: file)
        XCTAssertEqual(again.record(task.number)?.conversation, id)
        XCTAssertEqual(again.count(of: "resumed", for: task.number, since: Date().addingTimeInterval(-60)), 1)
        try again.delete(task.number)
        XCTAssertNil(again.record(task.number))
        XCTAssertGreaterThan(try again.create(title: "c", instructions: "d", origin: nil).number, task.number)
    }
}
