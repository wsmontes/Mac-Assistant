import XCTest
@testable import AssistantCore

final class VoiceIntentTests: XCTestCase {
    private func parse(_ text: String, approval: Bool = false, active: Bool = true) -> VoiceIntent {
        VoiceIntentParser.parse(text, hasPendingApproval: approval, hasActiveTasks: active)
    }

    func testNewRequestIsDelegatedEvenWhileBusy() {
        XCTAssertEqual(parse("abre o email e me ajuda com essa thread"), .delegate("abre o email e me ajuda com essa thread"))
        XCTAssertEqual(parse("Open my mail", active: false), .delegate("Open my mail"))
    }
    func testRedirectCuesSteerTheCurrentTask() {
        XCTAssertEqual(parse("Na verdade, procura só no Canadá"), .steer(task: nil, text: "Na verdade, procura só no Canadá"))
        XCTAssertEqual(parse("espera, muda o plano"), .steer(task: nil, text: "espera, muda o plano"))
        XCTAssertEqual(parse("actually look at amazon.ca"), .steer(task: nil, text: "actually look at amazon.ca"))
    }
    func testRedirectWithoutActiveTaskStartsOne() {
        XCTAssertEqual(parse("na verdade pesquisa capacetes", active: false), .delegate("na verdade pesquisa capacetes"))
    }
    func testAddressingATaskByNumber() {
        XCTAssertEqual(parse("Na tarefa dois, procura também no eBay"), .steer(task: 2, text: "procura também no eBay"))
        XCTAssertEqual(parse("task 1: use only reviews"), .steer(task: 1, text: "use only reviews"))
    }
    func testStopping() {
        XCTAssertEqual(parse("para"), .stop(task: nil))
        XCTAssertEqual(parse("cancela a tarefa três"), .stop(task: 3))
        XCTAssertEqual(parse("para tudo"), .stopAll)
        XCTAssertEqual(parse("cancel everything"), .stopAll)
    }
    func testStatus() {
        XCTAssertEqual(parse("como está indo?"), .status(task: nil))
        XCTAssertEqual(parse("como está indo a tarefa 2"), .status(task: 2))
    }
    func testApprovalsOnlyWhenOneIsWaiting() {
        XCTAssertEqual(parse("sim", approval: true), .approve)
        XCTAssertEqual(parse("não", approval: true), .deny)
        XCTAssertEqual(parse("sim", approval: false), .delegate("sim"))
    }
}
