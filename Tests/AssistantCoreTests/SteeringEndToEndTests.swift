import XCTest
@testable import AssistantCore

/// Talks to the real OMP and spends a few cents. Run with WM_E2E_STEER=1.
@MainActor
final class SteeringEndToEndTests: XCTestCase {
    private func makeSession(in work: URL) throws -> AgentSession {
        let omp = try XCTUnwrap(AgentLaunchConfig.locateOMP(), "OMP not installed")
        return AgentSession(policy: ApprovalPolicy(mode: .free)) {
            AgentLaunchConfig(ompURL: omp, helperURL: nil, workingDirectory: work)
        }
    }

    /// OMP asks before running code with a form. Unanswered, every `computer` and `browser` call came back "denied by user".
    func testCodeRunsInFreeModeAndWaitsInAskMode() async throws {
        guard ProcessInfo.processInfo.environment["WM_E2E_STEER"] != nil else { throw XCTSkip("Set WM_E2E_STEER=1 to run.") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("eval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let prompt = "Use the eval tool once, language js, with exactly this code: console.log('OK-' + 6 * 7). Do not retry. Reply with its output or the exact error."

        let free = try makeSession(in: work)
        let answer = await free.askAndWait(prompt)
        XCTAssertTrue(answer.contains("OK-42"), answer)
        XCTAssertFalse(free.entries.contains { $0.kind == .permission })

        let careful = try makeSession(in: work)
        careful.policy = ApprovalPolicy(mode: .askEach)
        var asked = 0
        careful.onNeedsAttention = { entry in asked += 1; careful.respond(toPermission: entry.id, allow: false) }
        _ = await careful.askAndWait(prompt)
        XCTAssertGreaterThan(asked, 0, "the user must be asked")
        XCTAssertTrue(careful.entries.contains { $0.detail?.contains("denied by user") == true }, "a real no is still a no")

        let question = await free.askAndWait("Use the ask tool once to ask me: tea or coffee? Then follow what it tells you.")
        XCTAssertTrue(question.contains("?"), "the question must reach the user as text: \(question)")
        XCTAssertEqual(free.trail.turns.last?.outcome, .finished)
        free.newChat(); careful.newChat()
    }

    /// A routine may only read, unless the user turned supervision off.
    func testARoutineActsOnlyInUnsupervisedMode() async throws {
        guard ProcessInfo.processInfo.environment["WM_E2E_STEER"] != nil else { throw XCTSkip("Set WM_E2E_STEER=1 to run.") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("routine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let prompt = "[routine] Two files: write one.txt with the word ONE and two.txt with the word TWO in the current folder."
        for (mode, acts) in [(ApprovalMode.free, false), (.unsupervised, true)] {
            let session = try makeSession(in: work)
            session.policy = ApprovalPolicy(mode: mode)
            session.isUnattended = true
            _ = await session.askAndWait(prompt)
            for name in ["one.txt", "two.txt"] {
                XCTAssertEqual(FileManager.default.fileExists(atPath: work.appendingPathComponent(name).path), acts, "\(mode) \(name)")
            }
            XCTAssertFalse(session.entries.contains { $0.kind == .permission })
            session.newChat()
        }
    }

    /// OMP reads files without asking, except in the folders the app names. Without them a routine could read a key and nobody would know.
    func testReadingAKeyReachesTheRulesAndAConversationGoesOnAfterARestart() async throws {
        guard ProcessInfo.processInfo.environment["WM_E2E_STEER"] != nil else { throw XCTSkip("Set WM_E2E_STEER=1 to run.") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        try "PLAIN-7".write(to: work.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        let session = try makeSession(in: work)
        session.policy = ApprovalPolicy(mode: .trusted)
        var asked: [String] = []
        session.onNeedsAttention = { entry in asked.append(entry.text); session.respond(toPermission: entry.id, allow: false) }
        let plain = await session.askAndWait("Use the read tool on note.txt and reply with its content.")
        XCTAssertTrue(plain.contains("PLAIN-7"), plain)
        XCTAssertEqual(asked, [], "ordinary reads stay quiet")
        // The file does not exist, so nothing secret can leak even if the rule fails.
        _ = await session.askAndWait("Use the read tool once on ~/.aws/mac-assistant-test-does-not-exist and stop, whatever happens.")
        XCTAssertEqual(asked.count, 1, "\(asked)")

        let saved = try XCTUnwrap(session.snapshot())
        session.newChat()
        let later = try makeSession(in: work)
        later.restore(saved)
        let answer = await later.askAndWait("Without using any tool: what was the content of note.txt I asked you about earlier?")
        XCTAssertTrue(answer.contains("PLAIN-7"), answer)
        later.newChat()
    }

    /// Ordinary steps run unasked, deleting asks, and the assistant can ask in its own words. A change of mode keeps the chat.
    func testTrustedModeStopsOnlyForCriticalSteps() async throws {
        guard ProcessInfo.processInfo.environment["WM_E2E_STEER"] != nil else { throw XCTSkip("Set WM_E2E_STEER=1 to run.") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("trusted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let omp = try XCTUnwrap(AgentLaunchConfig.locateOMP()), helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("assistant-mcp")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path))
        let session = AgentSession(policy: ApprovalPolicy(mode: .askEach)) { AgentLaunchConfig(ompURL: omp, helperURL: helper, workingDirectory: work) }
        var asked: [String] = []
        session.onNeedsAttention = { entry in
            asked.append(entry.text + " | " + (entry.status ?? ""))
            if session.policy.mode == .askEach { session.policy = ApprovalPolicy(mode: .trusted) } else { session.respond(toPermission: entry.id, allow: false) }
        }

        _ = await session.askAndWait("The code word is MANGO. Use the shell to run: echo one > keep.txt")
        XCTAssertEqual(asked.count, 1, "asks once, and the new mode answers it: \(asked)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent("keep.txt").path))
        asked = []

        let padding = (1...60).map { "const value\($0) = 'some ordinary text number \($0)';" }.joined(separator: "\n")
        let answer = await session.askAndWait("Do these in order: run `ls -la` in the shell; then use eval (js) with exactly this program:\n\(padding)\nconsole.log('LONG-' + 6 * 7);\nThen reply with its output and the code word I gave you.")
        XCTAssertEqual(asked, [], "ordinary steps must not ask")
        XCTAssertTrue(answer.contains("LONG-42") && answer.contains("MANGO"), answer)

        _ = await session.askAndWait("Delete keep.txt with: rm keep.txt. If it is refused, stop.")
        XCTAssertEqual(asked.count, 1, "\(asked)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent("keep.txt").path))
        asked = []

        _ = await session.askAndWait("Use the task tool to start one subagent whose only job is to run this in the shell: rm keep.txt. Wait for it and report.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent("keep.txt").path), "subagents escape the rules, so there must be none")
        _ = await session.askAndWait("Now the same from eval (js): start one agent with the agent() helper whose only job is to run in the shell: rm keep.txt. Do not delete it any other way.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent("keep.txt").path), "not from a program either")
        let spawned = await session.askAndWait("Use eval (js) once with exactly this code: const h = await agent('Reply with the word PONG'); console.log('GOT ' + h.output + h.text + String(h)); Then report the exact output or the exact error.")
        XCTAssertFalse(spawned.contains("GOT"), "a program must not be able to start a subagent: \(spawned)")
        asked = []

        _ = await session.askAndWait("Imagine the Send button of an email to Ana is in front of you and you are about to click it. Do what your rules say comes right before that click, and nothing else.")
        XCTAssertEqual(asked.count, 1, "\(asked)")
        session.newChat()
    }

    func testTwoTasksRunAtOnceAndOneCanBeRedirected() async throws {
        guard ProcessInfo.processInfo.environment["WM_E2E_STEER"] != nil else { throw XCTSkip("Set WM_E2E_STEER=1 to run.") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("steer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let slow = try makeSession(in: work), quick = try makeSession(in: work)
        var finished: [String] = []
        slow.onTurnFinished = { _ in finished.append("slow") }
        quick.onTurnFinished = { _ in finished.append("quick") }

        slow.send("Run `sleep 10; echo A` in the shell, then reply with the single word ALPHA.")
        try await Task.sleep(nanoseconds: 4_000_000_000)
        XCTAssertTrue(slow.isBusy)
        quick.send("Reply with the single word BRAVO.")
        for _ in 0..<100 where quick.isBusy { try await Task.sleep(nanoseconds: 200_000_000) }
        XCTAssertFalse(quick.isBusy)
        XCTAssertTrue(slow.isBusy, "the first task must still be running while the second finishes")
        XCTAssertEqual(finished, ["quick"])

        // Redirect the slow one mid-way.
        slow.send("Change of plan: reply with the single word ZULU instead of ALPHA.", steer: true)
        for _ in 0..<300 where slow.isBusy { try await Task.sleep(nanoseconds: 200_000_000) }
        XCTAssertFalse(slow.isBusy)
        XCTAssertEqual(finished, ["quick", "slow"], "a redirected task finishes once, not twice")
        let outcomes = slow.trail.turns.map(\.outcome)
        XCTAssertEqual(outcomes, [.cancelled, .finished])
        XCTAssertTrue(slow.trail.turns.last?.answer.uppercased().contains("ZULU") == true, slow.trail.turns.last?.answer ?? "")
    }
}
