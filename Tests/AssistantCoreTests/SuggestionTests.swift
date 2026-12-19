import XCTest
@testable import AssistantCore

final class SuggestionTests: XCTestCase {
    func testOnlyNamesAreReadAndPrivateOnesAreLeftOut() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glimpse-\(UUID().uuidString)/Documents")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Viagem/node_modules"), withIntermediateDirectories: true)
        for name in ["Viagem/roteiro.md", "senhas.txt", ".oculto", "passaporte wagner.pdf", "Viagem/node_modules/x.js"] { try "conteúdo".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        XCTAssertEqual(Set(FileGlimpse.look(in: [root]).map(\.name)), ["Viagem/", "roteiro.md"])
        XCTAssertTrue(FileGlimpse.look(in: [root], now: Date().addingTimeInterval(90 * 86_400)).isEmpty)
    }

    func testAnswersAreCheckedAndDismissedOnesStayAway() async {
        var ground = SuggestionGround()
        ground.dismissed = ["Não quero isto"]
        let model = FixedModel(answer: #"{"suggestions":[{"title":"Não quero isto","prompt":"faça de novo isso","reason":"x"},{"title":"Fechar o roteiro","prompt":"Termine o roteiro da viagem","reason":"mudou ontem","symbol":"rm -rf"},{"title":"x","prompt":"y"}]}"#)
        let list = await SuggestionMaker.ask(model, ground)
        XCTAssertEqual(list, [Suggestion(title: "Fechar o roteiro", reason: "mudou ontem", prompt: "Termine o roteiro da viagem", symbol: "sparkles")])
        let none = await SuggestionMaker.ask(FixedModel(answer: "nada"), ground)
        XCTAssertNil(none)
    }

    func testWithoutAModelUnfinishedWorkComesFirst() {
        var ground = SuggestionGround()
        XCTAssertTrue(SuggestionMaker.plain(ground).isEmpty)
        ground.unfinished = ["Relatório"]
        ground.materials = [("m-12345678", "Infográfico", Date())]
        XCTAssertEqual(SuggestionMaker.plain(ground).map(\.symbol), ["play.circle", "doc.richtext"])
    }
}

final class MaterialCardTests: XCTestCase {
    func testOnlyWhatWasMadeBecomesACard() {
        var trail = TrailBuilder()
        trail.beginTurn(goal: "x")
        func run(_ id: String, _ text: String, status: String = "completed") {
            trail.apply(["sessionUpdate": "tool_call", "toolCallId": .string(id), "title": "t"])
            trail.apply(["sessionUpdate": "tool_call_update", "toolCallId": .string(id), "status": .string(status), "rawOutput": ["content": [["type": "text", "text": .string(text)]]]])
        }
        run("1", "{\n \"material_id\" : \"m-0a1b2c3d\"}")
        run("2", #"[{"id":"m-ffffffff"}]"#)
        run("3", #"{\"material_id\": \"m-0a1b2c3e\"}"#)
        run("4", #"{"material_id": "m-0a1b2c3f"}"#, status: "failed")
        run("5", #"{"material_id": "m-0a1b2c3d"}"#)
        XCTAssertEqual(trail.current?.materials, ["m-0a1b2c3d", "m-0a1b2c3e"])
    }

    func testOldConversationsStillOpen() throws {
        var trail = TrailBuilder(); trail.beginTurn(goal: "x"); trail.endTurn()
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(trail.turns[0])) as! [String: Any]
        json["materials"] = nil
        XCTAssertNil(try JSONDecoder().decode(TrailTurn.self, from: JSONSerialization.data(withJSONObject: json)).materials)
    }
}
