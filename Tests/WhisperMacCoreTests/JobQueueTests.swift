import XCTest
@testable import WhisperMacCore

private struct FakeEngine: TranscriptionEngine {
    let displayName = "Fake"
    func transcribe(fileURL: URL, language: String?) async throws -> [Segment] {
        if fileURL.lastPathComponent == "bad.wav" { throw AppleSpeechError.unavailable }
        try await Task.sleep(nanoseconds: 20_000_000)
        return [Segment(start: 0, end: 1, text: fileURL.lastPathComponent)]
    }
}

@MainActor
final class JobQueueTests: XCTestCase {
    func testRunsJobsInOrderAndRecordsFailures() async throws {
        let queue = JobQueue(
            settingsProvider: { TranscriptionSettings(engine: .whisper, model: .base, language: "auto") },
            engineFactory: { _ in FakeEngine() }
        )
        var finished: [String] = []
        queue.onJobFinished = { finished.append($0.fileURL.lastPathComponent) }

        queue.add([URL(fileURLWithPath: "/tmp/a.wav"), URL(fileURLWithPath: "/tmp/bad.wav"), URL(fileURLWithPath: "/tmp/c.wav")])
        XCTAssertEqual(queue.jobs.count, 3)
        for _ in 0..<100 where finished.count < 3 { try await Task.sleep(nanoseconds: 20_000_000) }

        XCTAssertEqual(finished, ["a.wav", "bad.wav", "c.wav"])
        XCTAssertFalse(queue.isRunning)
        let byName = Dictionary(uniqueKeysWithValues: queue.jobs.map { ($0.fileURL.lastPathComponent, $0) })
        XCTAssertEqual(byName["a.wav"]?.state, .finished)
        XCTAssertEqual(byName["a.wav"]?.segments.first?.text, "a.wav")
        if case .failed = byName["bad.wav"]?.state {} else { XCTFail("bad.wav should fail") }
        XCTAssertEqual(byName["c.wav"]?.state, .finished)
    }
}
