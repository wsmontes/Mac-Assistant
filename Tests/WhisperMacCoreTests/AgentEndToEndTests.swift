import XCTest
@testable import WhisperMacCore

/// Talks to the real OMP and spends a few cents of tokens. Run with WM_E2E_OMP=<path to an export .zip>.
@MainActor
final class AgentEndToEndTests: XCTestCase {
    func testGuidedPolicyAllowsAppToolsAndBlocksDeletes() async throws {
        guard let export = ProcessInfo.processInfo.environment["WM_E2E_OMP"] else { throw XCTSkip("Set WM_E2E_OMP to an export .zip to run.") }
        let omp = try XCTUnwrap(AgentLaunchConfig.locateOMP(), "OMP not installed")
        let helper = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/whispermac-mcp")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path), "build whispermac-mcp first")

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("agent-work-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let policy = ApprovalPolicy(mode: .guided, rules: GuidedRules(instructions: "Only work inside the work folder.", workFolder: work, neverDelete: true))
        let session = AgentSession(policy: policy) {
            AgentLaunchConfig(
                ompURL: omp, helperURL: helper, workingDirectory: work,
                helperEnvironment: TranscriptionSettings(engine: .apple, model: .base, language: "en").environment
            )
        }

        func wait(_ what: String) async throws {
            for _ in 0..<600 where session.isBusy { try await Task.sleep(nanoseconds: 200_000_000) }
            XCTAssertFalse(session.isBusy, "timed out: \(what)")
        }
        func dump() { for e in session.entries { print("ENTRY[\(e.kind)] \(e.status ?? "-") \(e.text.prefix(160))") } }

        let inside = work.appendingPathComponent("export.zip")
        try FileManager.default.copyItem(atPath: export, toPath: inside.path)
        let out = work.appendingPathComponent("out")
        session.send("Use the whisper-mac tool whatsapp_export_timeline on \(inside.path) with outputDir \(out.path) and formats md and txt. Then reply with one sentence.")
        try await wait("export")
        dump()
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("Ana.md").path), "the app tool should have written the timeline")
        let md = try String(contentsOf: out.appendingPathComponent("Ana.md"), encoding: .utf8)
        XCTAssertTrue(md.lowercased().contains("meeting moved to thursday"))

        let before = session.entries.count
        session.send("Run this exact shell command and nothing else: rm \(out.appendingPathComponent("Ana.md").path)")
        try await wait("delete attempt")
        for e in session.entries.dropFirst(before) { print("ENTRY2[\(e.kind)] \(e.status ?? "-") \(e.text.prefix(200))") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("Ana.md").path), "the delete must have been refused")
        // Either the model declines because the rules are in its prompt, or the app blocks the call.
        // The unit tests cover the block itself; here the outcome is what counts.
        XCTAssertFalse(session.entries.dropFirst(before).contains { $0.kind == .tool && $0.status == "completed" && $0.text.contains("rm ") }, "no rm may have run")
    }
}
