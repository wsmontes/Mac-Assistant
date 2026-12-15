import XCTest
@testable import AssistantCore

final class ProcessRunnerTests: XCTestCase {
    func testDrainsLargeStdoutAndStderrSimultaneouslyWithoutDeadlock() async throws {
        let script = "i=0; while [ $i -lt 2000 ]; do printf 'OUT-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n' $i; printf 'ERR-%04d-yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\\n' $i >&2; i=$((i+1)); done"
        let output = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                                 timeout: 10, maxOutputBytes: 500_000)
        XCTAssertFalse(output.timedOut)
        XCTAssertEqual(output.terminationStatus, 0)
        XCTAssertEqual(output.stdoutText.count(where: { $0 == "\n" }), 2000)
        XCTAssertEqual(output.stderrText.count(where: { $0 == "\n" }), 2000)
        XCTAssertTrue(output.stdoutText.contains("OUT-1999"))
        XCTAssertTrue(output.stderrText.contains("ERR-1999"))
    }

    func testTimeoutTerminatesProcessPromptly() async throws {
        let started = Date()
        let output = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], timeout: 0.2)
        XCTAssertTrue(output.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
    }

    func testTaskCancellationKillsTheProcess() async throws {
        let started = Date()
        let task = Task {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], timeout: 30)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled process should throw CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
    }

    func testStdinIsDeliveredAndOutputIsCapped() async throws {
        let payload = Data(String(repeating: "a", count: 100_000).utf8)
        let output = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                                                 stdin: payload, timeout: 5, maxOutputBytes: 1000)
        XCTAssertEqual(output.terminationStatus, 0)
        XCTAssertEqual(output.stdout.count, 1000)
        XCTAssertTrue(output.outputTruncated)
    }
}

final class StateSyncSecurityTests: XCTestCase {
    func testRemoteValidationRejectsOptionInjectionAndBadShapes() {
        XCTAssertEqual(try StateSync.ownerName("wagner/repo"), "wagner/repo")
        XCTAssertThrowsError(try StateSync.ownerName("--upload-pack=evil"))
        XCTAssertThrowsError(try StateSync.ownerName("not-a-repo"))
        XCTAssertThrowsError(try StateSync.ownerName("owner/repo\nmore"))
        XCTAssertThrowsError(try StateSync.validatedURL("-e https://example.com"))
        XCTAssertThrowsError(try StateSync.validatedURL("http://example.com/repo.git"), "plain http is rejected")
        XCTAssertNoThrow(try StateSync.validatedURL("https://github.com/owner/repo.git"))
        XCTAssertNoThrow(try StateSync.validatedURL("git@github.com:owner/repo.git"))
    }

    func testSQLiteMemorySyncsConsistentlyBetweenMachines() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("sync-sqlite-\(UUID().uuidString)")
        let remote = base.appendingPathComponent("remote.git")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try StateSync.run("git", ["init", "--bare", "-b", "main", remote.path], in: base)

        func clone(_ name: String) throws -> StateSync {
            let support = base.appendingPathComponent(name)
            try fm.createDirectory(at: support, withIntermediateDirectories: true)
            let sync = StateSync(support: support)
            try StateSync.run("git", ["clone", remote.path, sync.copy.path], in: support)
            return sync
        }
        let machineA = try clone("a"), machineB = try clone("b")
        let memoryA = MemoryStore(file: machineA.support.appendingPathComponent("Memory.sqlite"))
        _ = try memoryA.remember("Prefiro café sem açúcar", origin: "conductor")
        _ = try machineA.sync()
        _ = try machineB.sync()
        let notes = MemoryStore(file: machineB.support.appendingPathComponent("Memory.sqlite")).all()
        XCTAssertEqual(notes.map(\.text), ["Prefiro café sem açúcar"])
        XCTAssertEqual(notes.first?.origin, "conductor")
    }

    func testApplyRefusesASymlinkFromTheRepository() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("sync-security-\(UUID().uuidString)")
        let remote = base.appendingPathComponent("remote.git")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try StateSync.run("git", ["init", "--bare", "-b", "main", remote.path], in: base)

        func clone(_ name: String) throws -> StateSync {
            let support = base.appendingPathComponent(name)
            try fm.createDirectory(at: support, withIntermediateDirectories: true)
            let sync = StateSync(support: support)
            try StateSync.run("git", ["clone", remote.path, sync.copy.path], in: support)
            return sync
        }
        let a = try clone("a"), b = try clone("b")
        try Data("{\"x\":1}".utf8).write(to: a.support.appendingPathComponent("Config.json"))
        _ = try a.sync()

        let evil = a.copy.appendingPathComponent("extensions/evil")
        let link = a.copy.appendingPathComponent("extensions/link")
        try fm.createDirectory(at: evil, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: evil.appendingPathComponent("manifest.json"))
        try fm.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/etc/passwd"))
        _ = try StateSync.run("git", ["add", "-A", "--", "extensions"], in: a.copy)
        _ = try StateSync.run("git", ["commit", "-m", "symlink"], in: a.copy)
        _ = try StateSync.run("git", ["push", "origin", "HEAD"], in: a.copy)

        XCTAssertThrowsError(try b.sync()) { error in
            XCTAssertTrue(error.localizedDescription.contains("symlink"), error.localizedDescription)
        }
        XCTAssertFalse(fm.fileExists(atPath: b.support.appendingPathComponent("Extensions/link").path))
    }
}
