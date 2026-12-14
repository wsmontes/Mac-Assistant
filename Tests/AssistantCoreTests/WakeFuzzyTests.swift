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
    func testALoneGreetingWakesTheAssistant() {
        XCTAssertEqual(m.match("Oi."), .wake)
        XCTAssertEqual(m.match("Hey"), .wake)
        XCTAssertEqual(m.match("Oi, tudo bem com você?"), .ignored)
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

final class GateHysteresisTests: XCTestCase {
    func testADipBetweenWordsDoesNotCutTheUtteranceShort() {
        var gate = SpeechGate(threshold: 0.02, minimumSpeech: 0.25, endSilence: 0.5)
        XCTAssertEqual(gate.feed(level: 0.03, seconds: 0.1), .speechStarted)
        // Softer than the start threshold but louder than half of it: still speech.
        for _ in 0..<4 { XCTAssertNil(gate.feed(level: 0.015, seconds: 0.1)) }
        XCTAssertNil(gate.feed(level: 0.04, seconds: 0.1))
        var ended: SpeechGate.Event?
        for _ in 0..<6 { ended = gate.feed(level: 0.001, seconds: 0.1) ?? ended }
        if case .speechEnded(let duration)? = ended { XCTAssertGreaterThan(duration, 0.5) } else { XCTFail("expected the utterance to end normally, got \(String(describing: ended))") }
    }
}
