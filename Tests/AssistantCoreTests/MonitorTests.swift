import XCTest
@testable import AssistantCore

final class MonitorTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock(); private var values: [Finding] = []
        func add(_ new: [Finding]) { lock.withLock { values += new } }
        var all: [Finding] { lock.withLock { values } }
    }

    func testOneStuckMonitorDoesNotHoldUpTheOthers() async {
        let board = MonitorBoard(file: nil)
        await board.register(Monitor(id: "stuck", name: "Stuck", every: 60, timeout: 0.3) { Thread.sleep(forTimeInterval: 3); return .init("never") })
        await board.register(Monitor(id: "broken", name: "Broken", every: 60) { throw MaterialError("no luck") })
        await board.register(Monitor(id: "fine", name: "Fine", every: 60) { .init("ok") })
        let started = Date()
        await board.runAll()
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        let reports = await board.all()
        XCTAssertEqual(reports.map(\.failed), [true, true, false])
        XCTAssertEqual(reports.last?.line, "ok")
    }

    func testAProblemIsReportedOnceAndKeptWhileTheCheckFails() async {
        let box = Box(), switchboard = Box()
        let board = MonitorBoard(file: nil) { _, new in box.add(new) }
        await board.register(Monitor(id: "m", name: "M", every: 0) {
            if !switchboard.all.isEmpty { throw MaterialError("cannot look") }
            return .init("", [Finding("m:1", .problem, title: "Bad")])
        })
        await board.runAll(); await board.runAll()
        XCTAssertEqual(box.all.count, 1)
        switchboard.add([Finding("x", .note, title: "")])
        await board.runAll()
        let reports = await board.all()
        XCTAssertEqual(reports.first?.findings.count, 1)
        XCTAssertEqual(reports.first?.failed, true)
    }

    func testReviewCatchesFilesThatWereNeverMade() {
        let answer = "Pronto: `/Users/x/relatorio.pdf` e `/Users/x/existe.txt`. Veja `~/Documents/*.md` e `/Users/x/existe.txt:12`."
        XCTAssertEqual(WorkReview.contradictions(answer: answer, turn: nil) { $0 == "/Users/x/existe.txt" }, ["It names /Users/x/relatorio.pdf, which does not exist."])
    }

    func testAnUnsureReviewerStopsNothing() async {
        let nonsense = await WorkReview.ask(FixedModel(answer: "hmm"), request: "a", turn: nil, answer: "b", contradictions: [])
        XCTAssertNil(nonsense)
        let vague = await WorkReview.ask(FixedModel(answer: #"{"complete": false, "missing": ""}"#), request: "a", turn: nil, answer: "b", contradictions: [])
        XCTAssertNil(vague)
        let clear = await WorkReview.ask(FixedModel(answer: #"{"complete": false, "missing": "Falta o PDF."}"#), request: "a", turn: nil, answer: "b", contradictions: [])
        XCTAssertEqual(clear, .init(complete: false, missing: "Falta o PDF."))
    }

    func testResultsLeftInTheWorkFolderAreRescuedOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rescue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("Agent")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try "<p>x</p>".write(to: work.appendingPathComponent("relatorio.html"), atomically: true, encoding: .utf8)
        try "print(1)".write(to: work.appendingPathComponent("script.py"), atomically: true, encoding: .utf8)
        let store = try MaterialStore(folder: root.appendingPathComponent("V"), support: root.appendingPathComponent("S"))
        XCTAssertEqual(Checks.materials(store, workFolder: work).findings, [])
        XCTAssertEqual(store.all().count, 0, "still being written")
        _ = Checks.materials(store, workFolder: work, now: Date().addingTimeInterval(300))
        _ = Checks.materials(store, workFolder: work, now: Date().addingTimeInterval(300))
        XCTAssertEqual(store.all().map(\.title), ["Relatorio"])
    }
}
