import XCTest
@testable import AssistantCore

final class WakeFuzzyTests: XCTestCase {
    private let m = WakeWordMatcher(phrases: WakeWordMatcher.defaultPhrases)
    func testMisheardWakePhrases() {
        XCTAssertEqual(m.match("Game Mac, What time is it?"), .command("What time is it?"))
        XCTAssertEqual(m.match("K. Mac, what time is it?"), .command("what time is it?"))
        XCTAssertEqual(m.match("Oi Neck, que horas são"), .command("que horas são"))
        XCTAssertEqual(m.match("Ei Mack"), .wake)
    }
    func testOrdinarySpeechStaysIgnored() {
        XCTAssertEqual(m.match("the mac is fast"), .ignored)
        XCTAssertEqual(m.match("I bought a mac yesterday"), .ignored)
        XCTAssertEqual(m.match("que horas são"), .ignored)
    }
}

final class GoodbyeTests: XCTestCase {
    func testEndsTheSession() {
        for phrase in ["Tchau!", "Valeu, tchau", "É só isso", "Obrigado, é só isso.", "That's all", "Bye"] {
            XCTAssertTrue(WakeWordMatcher.isGoodbye(phrase), phrase)
        }
    }
    func testOrdinaryRequestsDoNot() {
        for phrase in ["Abre o Facebook", "Me diz o tchau em japonês e depois abre o Safari", "Quanto é 2 mais 2"] {
            XCTAssertFalse(WakeWordMatcher.isGoodbye(phrase), phrase)
        }
    }
}
