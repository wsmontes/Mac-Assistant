import XCTest
@testable import WhisperMacCore

final class AppleSpeechTests: XCTestCase {
    func testTranscribesSpokenFile() async throws {
        guard let path = ProcessInfo.processInfo.environment["WM_SAMPLE_AUDIO"] else {
            throw XCTSkip("Set WM_SAMPLE_AUDIO to an audio file to run this test.")
        }
        try XCTSkipUnless(AppleSpeechTranscriber.isAvailable)
        let segments = try await AppleSpeechTranscriber().transcribe(fileURL: URL(fileURLWithPath: path), language: "en")
        print("SEGMENTS:", segments)
        XCTAssertTrue(segments.map(\.text).joined(separator: " ").lowercased().contains("transcription"))
    }
}
