import XCTest
@testable import AssistantCore

/// The real OMP builds a window from a plain request. Needs the packaged app running (it hosts the window).
/// Run with WM_E2E_BUILD=1.
@MainActor
final class SelfExtensionEndToEndTests: XCTestCase {
    func testAssistantBuildsAWindowFromAPlainRequest() async throws {
        guard ProcessInfo.processInfo.environment["WM_E2E_BUILD"] != nil else { throw XCTSkip("Set WM_E2E_BUILD=1 to run.") }
        let omp = try XCTUnwrap(AgentLaunchConfig.locateOMP())
        let helper = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/assistant-mcp")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path))

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("self-ext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let session = AgentSession(policy: ApprovalPolicy(mode: .free)) {
            AgentLaunchConfig(ompURL: omp, helperURL: helper, workingDirectory: work)
        }
        session.send("Crie uma janela nova no app com um timer pomodoro simples: 25 minutos, com botões iniciar, pausar e zerar. Chame a extensão de pomodoro. Abra a janela para mim quando terminar.")
        for _ in 0..<1500 where session.isBusy { try await Task.sleep(nanoseconds: 200_000_000) }
        for e in session.entries { print("ENTRY[\(e.kind)] \(e.status ?? "-") \(e.text.prefix(150).replacingOccurrences(of: "\n", with: " "))") }
        XCTAssertFalse(session.isBusy, "timed out")

        let store = ExtensionStore()
        let info = try XCTUnwrap(store.list().first { $0.id.contains("pomodoro") }, "no pomodoro extension was created")
        XCTAssertTrue(info.isValid, info.problems.joined(separator: "; "))
        XCTAssertFalse(try store.history(id: info.id).isEmpty)
        print("E2E EXTENSION:", info.id, info.manifest?.windows?.map(\.title) ?? [])
    }
}
