import XCTest
@testable import AssistantCore

final class HistoryTests: XCTestCase {
    private func temporaryFile() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString).sqlite") }

    private func conversation(_ question: String, _ answer: String, at date: Date = Date(), kind: SavedConversation.Kind = .chat) -> SavedConversation {
        var trail = TrailBuilder()
        trail.beginTurn(goal: question, at: date)
        trail.apply(["sessionUpdate": "agent_message_chunk", "content": ["text": .string(answer)]], at: date)
        trail.endTurn(at: date)
        return SavedConversation(id: UUID(), kind: kind, title: question, created: date, updated: date,
                                 lines: [.init(kind: "user", text: question), .init(kind: "assistant", text: answer)], turns: trail.turns)
    }

    func testConversationsSurviveReopeningAndCanBeSearched() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let old = conversation("Qual o preço do capacete?", "O capacete HJC custa R$ 900.", at: Date(timeIntervalSinceNow: -100))
        let new = conversation("Organize a pasta", "Pronto.")
        do { let store = try HistoryStore(file: file); try store.save(old); try store.save(new) }

        let store = try HistoryStore(file: file)
        XCTAssertEqual(store.conversations().map(\.id), [new.id, old.id])
        XCTAssertEqual(store.conversations(matching: "PRECO hjc").map(\.id), [old.id])
        XCTAssertTrue(store.conversations(matching: "hjc").first?.excerpt.contains("hjc") ?? false)
        XCTAssertTrue(store.conversations(matching: "100%").isEmpty)
        XCTAssertEqual(store.conversation(old.id)?.turns.first?.answer, "O capacete HJC custa R$ 900.")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        try store.deleteConversation(old.id)
        XCTAssertNil(store.conversation(old.id))
    }

    func testTranscriptsAreKept() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let saved = SavedTranscript(id: UUID(), file: URL(fileURLWithPath: "/a/b.m4a"), created: Date(timeIntervalSince1970: 5), engine: "Whisper", elapsed: 2,
                                    segments: [Segment(start: 0, end: 1, text: "oi")])
        try HistoryStore(file: file).save(saved)
        XCTAssertEqual(try HistoryStore(file: file).transcripts(), [saved])
    }

    @MainActor
    func testAContinuedConversationTellsTheAgentWhatWasSaid() {
        let session = AgentSession(policy: ApprovalPolicy()) { AgentLaunchConfig(ompURL: nil, helperURL: nil, workingDirectory: URL(fileURLWithPath: "/")) }
        XCTAssertNil(session.snapshot())
        let saved = conversation("Meu código é 42", "Anotado.")
        session.restore(saved)
        XCTAssertEqual(session.entries.map(\.text), ["Meu código é 42", "Anotado."])
        XCTAssertEqual(session.snapshot()?.id, saved.id)
        session.send("Qual era?")
        let recap = session.recap()
        XCTAssertTrue(recap.contains("Meu código é 42") && recap.contains("Anotado."))
        XCTAssertFalse(recap.contains("Qual era?"), "the new message is sent on its own")
        session.newChat()
        XCTAssertEqual(session.recap(), "")
        XCTAssertNotEqual(session.conversationID, saved.id)
    }

    /// Closing a chat while it works must not leave its ending in the next one.
    @MainActor
    func testClosingAChatLeavesNothingBehind() async throws {
        let session = AgentSession(policy: ApprovalPolicy()) { AgentLaunchConfig(ompURL: nil, helperURL: nil, workingDirectory: URL(fileURLWithPath: "/")) }
        async let answer = session.askAndWait("x")
        while !session.isBusy { await Task.yield() }
        session.newChat()
        let text = await answer
        XCTAssertEqual(text, "")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(session.entries.isEmpty)
        XCTAssertFalse(session.isBusy)
    }

    func testNewerVersionsAreComparedByNumber() throws {
        func release(_ tag: String) throws -> Release {
            try XCTUnwrap(Release(json: Data(#"{"tag_name":"\#(tag)","html_url":"https://github.com/wsmontes/Mac-Assistant/releases/tag/\#(tag)"}"#.utf8)))
        }
        XCTAssertTrue(try release("v0.10.0").isNewer(than: "0.9.1"))
        XCTAssertTrue(try release("v0.3").isNewer(than: "0.2.9"))
        XCTAssertFalse(try release("v0.2.1").isNewer(than: "0.2.1"))
        XCTAssertFalse(try release("v0.2.1").isNewer(than: "0.2.2"))
        XCTAssertNil(Release(json: Data(#"{"tag_name":"v9","html_url":"https://example.com/x"}"#.utf8)), "only GitHub pages are opened")
        XCTAssertNil(Release(json: Data("{}".utf8)))
    }
}
