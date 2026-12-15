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
