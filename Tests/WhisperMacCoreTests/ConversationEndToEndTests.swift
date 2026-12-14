import XCTest
@testable import WhisperMacCore

/// Builds a real WhatsApp-style export (Ogg Opus voice notes) and runs the whole import.
/// Needs `say` and `ffmpeg`; skipped otherwise.
@MainActor
final class ConversationEndToEndTests: XCTestCase {
    private func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run(); p.waitUntilExit()
        if p.terminationStatus != 0 { throw XCTSkip("\(tool) failed") }
    }

    func testImportsZipTranscribesVoiceNotesAndExports() async throws {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg) && AppleSpeechTranscriber.isAvailable)

        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("e2e-\(UUID().uuidString)")
        let dir = base.appendingPathComponent("WhatsApp Chat - Ana")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let aiff = base.appendingPathComponent("v.aiff")
        try run("/usr/bin/say", ["-o", aiff.path, "The meeting is moved to Thursday afternoon."])
        try run(ffmpeg, ["-loglevel", "error", "-y", "-i", aiff.path, "-c:a", "libopus", "-b:a", "24k",
                         dir.appendingPathComponent("PTT-20240403-WA0001.opus").path])
        try """
        03/04/24 21:05 - Messages and calls are end-to-end encrypted.
        03/04/24 21:06 - Carla: Oi, tudo bem?
        03/04/24 21:07 - Carla: PTT-20240403-WA0001.opus (file attached)
        13/04/24 08:00 - Dani: Combinado
        """.write(to: dir.appendingPathComponent("_chat.txt"), atomically: true, encoding: .utf8)

        let zip = base.appendingPathComponent("export.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", dir.path, zip.path])

        let library = ConversationLibrary(
            settingsProvider: { TranscriptionSettings(engine: .apple, model: .base, language: "en") }
        )
        let job = library.add(zip)
        for _ in 0..<300 where job.state != .ready { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(job.state, .ready)

        let timeline = try XCTUnwrap(job.timeline)
        let voice = try XCTUnwrap(timeline.entries.first { $0.attachment?.kind == .audio })
        print("E2E TRANSCRIPT:", voice.transcriptText ?? "nil")
        XCTAssertTrue(voice.transcriptText?.lowercased().contains("thursday") == true)
        let md = TimelineFormat.md.render(timeline)
        XCTAssertTrue(md.lowercased().contains("> the meeting"))
        XCTAssertEqual(timeline.entries.count, 4)
        library.remove(job)
    }
}
