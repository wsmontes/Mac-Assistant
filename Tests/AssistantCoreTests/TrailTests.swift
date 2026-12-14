import XCTest
@testable import AssistantCore

/// These tests feed the builder with what OMP really sent (captured with `omp acp`, see docs/fixtures).
final class TrailTests: XCTestCase {
    private func fixture(_ name: String) throws -> [JSONValue] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("docs/fixtures/\(name).jsonl"), encoding: .utf8)
        return try text.split(separator: "\n").compactMap { line in
            let message = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
            guard message["method"]?.string == "session/update" else { return nil }
            return message["params"]?["update"]
        }
    }

    private func replay(_ name: String, goal: String = "Do the thing") throws -> TrailTurn {
        var builder = TrailBuilder()
        let start = Date(timeIntervalSince1970: 1_000)
        builder.beginTurn(goal: goal, at: start)
        for (index, update) in try fixture(name).enumerated() { builder.apply(update, at: start.addingTimeInterval(Double(index) * 0.1)) }
        builder.endTurn(.finished, at: start.addingTimeInterval(60))
        return try XCTUnwrap(builder.current)
    }

    // MARK: A planned task

    func testThePlanKeepsItsPhasesAndTheTodoToolIsNotAStep() throws {
        let turn = try replay("acp-plan-thoughts-write")
        let phases = turn.nodes.filter { $0.kind == .phase }
        XCTAssertFalse(phases.isEmpty, "the todo tool declares phases and they must survive")
        XCTAssertTrue(turn.hasPlan)
        for item in turn.items { XCTAssertNotNil(item.parent, "every planned item sits under its phase") }
        XCTAssertFalse(turn.steps.contains { $0.title == "todo" }, "bookkeeping is not work")
    }

    func testEveryItemIsDoneAtTheEndAndTheTurnReportsFullProgress() throws {
        let turn = try replay("acp-plan-thoughts-write")
        XCTAssertTrue(turn.items.allSatisfy { $0.state == .done })
        XCTAssertEqual(turn.progress.done, turn.progress.total)
        XCTAssertGreaterThan(turn.progress.total, 0)
        for phase in turn.nodes where phase.kind == .phase { XCTAssertEqual(turn.state(of: phase), .done) }
    }

    func testThoughtChunksJoinIntoFewNotesByMessage() throws {
        let updates = try fixture("acp-plan-thoughts-write")
        let chunks = updates.filter { $0["sessionUpdate"]?.string == "agent_thought_chunk" }.count
        let turn = try replay("acp-plan-thoughts-write")
        let thoughts = turn.nodes.filter { $0.kind == .thought }
        XCTAssertGreaterThan(chunks, thoughts.count * 3, "many chunks, few notes")
        XCTAssertFalse(thoughts.isEmpty)
        XCTAssertTrue(thoughts.allSatisfy { !($0.detail ?? "").isEmpty && $0.title.count <= 141 })
    }

    func testStepsAreAttachedToTheItemThatWasRunning() throws {
        let turn = try replay("acp-plan-thoughts-write")
        let attached = turn.steps.filter { $0.parent != nil }
        XCTAssertFalse(attached.isEmpty)
        for step in attached { XCTAssertEqual(turn.node(step.parent!)?.kind, .item) }
    }

    func testTheClosingMessageIsTheAnswerAndLeavesTheTrace() throws {
        let turn = try replay("acp-plan-thoughts-write")
        XCTAssertFalse(turn.answer.isEmpty)
        XCTAssertFalse(turn.traceNodes.contains { $0.id == turn.answerNode?.id })
        XCTAssertEqual(turn.headline, TrailText.firstSentence(turn.answer, limit: 140))
    }

    func testCostAndContextComeFromUsageUpdates() throws {
        let turn = try replay("acp-plan-thoughts-write")
        XCTAssertGreaterThan(turn.cost ?? 0, 0)
        XCTAssertGreaterThan(turn.contextUsed ?? 0, 0)
        XCTAssertGreaterThan(turn.contextSize ?? 0, turn.contextUsed ?? 0)
    }

    // MARK: Subagents

    func testSubagentsBecomeChildrenOfTheTaskCallWithTheirOwnState() throws {
        let turn = try replay("acp-subagents-yolo")
        let task = try XCTUnwrap(turn.steps.first { $0.title == "task" })
        let subs = turn.children(of: task.id).filter { $0.kind == .subagent }
        XCTAssertEqual(subs.count, 2)
        XCTAssertEqual(Set(subs.map(\.title)), ["SwiftAgentFiles", "SwiftCompanionFiles"])
        XCTAssertTrue(subs.allSatisfy { $0.state == .done })
        let info = try XCTUnwrap(subs.first?.subagent)
        XCTAssertEqual(info.agent, "scout")
        XCTAssertGreaterThan(info.tokens, 0)
        XCTAssertGreaterThan(info.toolCount, 0)
        XCTAssertNotNil(info.lastTool)
        XCTAssertFalse(turn.isSimple)
    }

    func testRepeatedProgressUpdatesDoNotDuplicateSubagents() throws {
        let turn = try replay("acp-subagents-yolo")
        XCTAssertEqual(turn.subagents.count, 2)
    }

    // MARK: Plan changes and edge cases

    func testAnItemTheAgentDropsIsMarkedReplacedWithTheThoughtBeforeIt() {
        var builder = TrailBuilder()
        builder.beginTurn(goal: "x")
        builder.apply(["sessionUpdate": "plan", "entries": [["content": "Search the site", "status": "in_progress"], ["content": "Summarize", "status": "pending"]]])
        builder.apply(["sessionUpdate": "agent_thought_chunk", "messageId": "m1", "content": ["type": "text", "text": "The site blocks scraping. Try the API instead."]])
        builder.apply(["sessionUpdate": "plan", "entries": [["content": "Call the API", "status": "in_progress"], ["content": "Summarize", "status": "pending"]]])
        let turn = builder.current!
        let dropped = turn.node("item:Search the site")
        XCTAssertEqual(dropped?.state, .replaced)
        XCTAssertEqual(dropped?.detail, "The site blocks scraping.")
        XCTAssertEqual(turn.node("item:Call the API")?.state, .running)
        XCTAssertEqual(turn.items.count, 2, "replaced items are not counted as the plan")
    }

    func testAFailedStepStaysInPlaceWithItsReason() {
        var builder = TrailBuilder()
        builder.beginTurn(goal: "x")
        builder.apply(["sessionUpdate": "tool_call", "toolCallId": "a", "name": "bash", "title": "$ make", "kind": "execute", "status": "pending"])
        builder.apply(["sessionUpdate": "tool_call_update", "toolCallId": "a", "status": "failed",
                       "rawOutput": ["content": [["type": "text", "text": "compiling\nerror: missing file\n[exit code 2]"]]]])
        let step = builder.current!.node("a")
        XCTAssertEqual(step?.state, .failed)
        XCTAssertEqual(step?.detail, "error: missing file")
        XCTAssertEqual(step?.toolKind, "execute")
    }

    func testAPlainQuestionIsSimpleAndNeedsNoTree() {
        var builder = TrailBuilder()
        builder.beginTurn(goal: "What is 2+2?")
        builder.apply(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Four. "]])
        builder.apply(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Easy."]])
        builder.endTurn()
        let turn = builder.current!
        XCTAssertTrue(turn.isSimple)
        XCTAssertEqual(turn.answer, "Four. Easy.")
        XCTAssertEqual(turn.headline, "Four.")
    }

    func testSpeechBetweenToolsIsNotTheAnswer() {
        var builder = TrailBuilder()
        builder.beginTurn(goal: "x")
        builder.apply(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Let me look."]])
        builder.apply(["sessionUpdate": "tool_call", "toolCallId": "a", "name": "read", "title": "read: a.txt", "kind": "read", "status": "pending"])
        XCTAssertNil(builder.current!.answerNode, "the last thing is a step, so nothing has been answered yet")
        builder.apply(["sessionUpdate": "tool_call_update", "toolCallId": "a", "status": "completed"])
        builder.apply(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "It says hello."]])
        XCTAssertEqual(builder.current!.answer, "It says hello.")
        XCTAssertEqual(builder.current!.traceNodes.filter { $0.kind == .say }.map(\.detail), ["Let me look."])
    }

    func testStoppingATurnMarksWhatWasRunningAsStoppedAndPlanItemsAsPending() {
        var builder = TrailBuilder()
        builder.beginTurn(goal: "x")
        builder.apply(["sessionUpdate": "plan", "entries": [["content": "Long job", "status": "in_progress"]]])
        builder.apply(["sessionUpdate": "tool_call", "toolCallId": "a", "name": "bash", "title": "$ sleep 100", "kind": "execute", "status": "pending"])
        builder.endTurn(.cancelled)
        let turn = builder.current!
        XCTAssertEqual(turn.node("a")?.state, .failed)
        XCTAssertEqual(turn.node("a")?.detail, "Stopped")
        XCTAssertEqual(turn.node("item:Long job")?.state, .pending)
        XCTAssertEqual(turn.headline, "Stopped")
    }

    func testCostIsPerTurnNotTheSessionTotal() {
        var builder = TrailBuilder()
        builder.beginTurn(goal: "one")
        builder.apply(["sessionUpdate": "usage_update", "used": 100, "size": 1000, "cost": ["amount": .number(0.01)]])
        builder.endTurn()
        builder.beginTurn(goal: "two")
        builder.apply(["sessionUpdate": "usage_update", "used": 300, "size": 1000, "cost": ["amount": .number(0.04)]])
        builder.endTurn()
        XCTAssertEqual(builder.turns[0].cost ?? 0, 0.01, accuracy: 1e-9)
        XCTAssertEqual(builder.turns[1].cost ?? 0, 0.03, accuracy: 1e-9)
    }

    func testTurnsSurviveAJSONRoundTrip() throws {
        let turn = try replay("acp-subagents-yolo")
        let data = try JSONEncoder().encode(turn)
        XCTAssertEqual(try JSONDecoder().decode(TrailTurn.self, from: data), turn)
    }

    func testASplitQuestionLosesNothing() {
        let question = "Faça um plano curto. Depois descubra onde o chat é desenhado? Só leitura!"
        let parts = TrailText.split(question)
        XCTAssertEqual(parts.title, "Faça um plano curto.")
        XCTAssertEqual(parts.rest, "Depois descubra onde o chat é desenhado? Só leitura!")
        XCTAssertEqual(TrailText.split("Uma só frase").title, "Uma só frase")
        XCTAssertEqual(TrailText.split("Uma só frase").rest, "")
        XCTAssertEqual(TrailText.split("Linha um\nlinha dois").rest, "linha dois")
        let long = String(repeating: "palavra ", count: 80)
        XCTAssertEqual(TrailText.split(long).title, long.trimmingCharacters(in: .whitespaces), "a long sentence stays whole")
    }

    func testFirstSentenceCutsAtTheSentenceOrTheLimit() {
        XCTAssertEqual(TrailText.firstSentence("Found it. Then more."), "Found it.")
        XCTAssertEqual(TrailText.firstSentence("No stop here\nsecond line"), "No stop here")
        XCTAssertEqual(TrailText.firstSentence(String(repeating: "a", count: 300), limit: 10), "aaaaaaaaaa…")
        XCTAssertEqual(TrailText.firstSentence("   "), "")
    }
}
