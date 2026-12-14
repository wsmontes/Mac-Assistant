import XCTest
@testable import WhisperMacCore

final class WhisperOfflineTests: XCTestCase {
    /// Run with WM_SAMPLE_AUDIO set and WHISPERMAC_MODELS_DIR pointing at a folder that already
    /// holds the base model. Combine with a network-denying sandbox to prove it works offline.
    func testBaseModelTranscribesFromLocalFolder() async throws {
        guard let path = ProcessInfo.processInfo.environment["WM_SAMPLE_AUDIO"] else {
            throw XCTSkip("Set WM_SAMPLE_AUDIO to run.")
        }
        let segments = try await Transcriber().transcribe(fileURL: URL(fileURLWithPath: path), model: .base, language: "en")
        print("WHISPER SEGMENTS:", segments)
        XCTAssertTrue(segments.map(\.text).joined(separator: " ").lowercased().contains("transcription"))
    }
}
