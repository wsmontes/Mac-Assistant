import XCTest
@testable import AssistantCore

final class PersistenceTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Memory

    func testLegacyMemoryJSONIsMigratedOnceWithOriginAndBackup() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacy = dir.appendingPathComponent("Memory.json")
        let json = """
        [{"id":"old1","text":"Minha filha se chama Luísa","tags":["família"],"created":"2025-01-02T03:04:05Z"}]
        """
        try Data(json.utf8).write(to: legacy)

        let store = MemoryStore(file: dir.appendingPathComponent("Memory.sqlite"))
        let notes = store.all()
        XCTAssertEqual(notes.map(\.id), ["old1"])
        XCTAssertEqual(notes.first?.origin, "legacy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Memory.json.migrated").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "legacy file is moved, not duplicated")
        XCTAssertTrue(store.search("luisa").first?.id == "old1")

        let reopened = MemoryStore(file: dir.appendingPathComponent("Memory.sqlite"))
        XCTAssertEqual(reopened.all().count, 1, "migration is idempotent")
        let note = try reopened.remember("Prefiro respostas curtas", tags: ["estilo"], origin: "conductor")
        XCTAssertEqual(note.origin, "conductor")
        XCTAssertEqual(MemoryStore(file: dir.appendingPathComponent("Memory.sqlite")).all().count, 2)
        XCTAssertTrue(reopened.contextBlock(for: "respostas curtas").contains("[conductor]"))
    }

    func testConcurrentMemoryWritesFromSeparateInstancesLoseNothing() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mem-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let stores = (0..<4).map { _ in MemoryStore(file: file) }
        let group = DispatchGroup()
        let errors = NSLock()
        var failures: [String] = []
        for (worker, store) in stores.enumerated() {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                for index in 0..<25 {
                    do {
                        _ = try store.remember("Fato \(worker)-\(index)", tags: ["w\(worker)"], origin: "agent:worker-\(worker)")
                    } catch {
                        errors.lock()
                        failures.append(error.localizedDescription)
                        errors.unlock()
                    }
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 20), .success)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
        let all = MemoryStore(file: file).all()
        XCTAssertEqual(all.count, 100)
        XCTAssertEqual(Set(all.map(\.id)).count, 100)
        XCTAssertEqual(Set(all.map(\.origin)).count, 4)
    }

    // MARK: Tasks

    func testTaskNumbersHistoryAndSafeRecoveryArePersistent() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Tasks.sqlite")
        let store = try TaskStore(file: file)
        let first = try store.create(title: "Open site", instructions: "open example", origin: "codex", state: .running)
        let second = try store.create(title: "Queued", instructions: "later", origin: nil, state: .queued)
        XCTAssertEqual(first.number, 1)
        XCTAssertEqual(second.number, 2)
        try store.appendEvent(first.number, kind: "tool_call", detail: "browser")
        try store.updateInstructions(first.number, instructions: "updated")

        // A new process opens the same file: running work is interrupted, never replayed.
        let reopened = try TaskStore(file: file)
        let recovered = reopened.recoverInterrupted(at: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(recovered.map(\.number), [first.number])
        XCTAssertEqual(reopened.record(first.number)?.state, .interrupted)
        XCTAssertEqual(reopened.record(first.number)?.instructions, "updated")
        XCTAssertEqual(reopened.queued().map(\.number), [second.number])
        XCTAssertEqual(reopened.events(for: first.number).map(\.kind), ["created", "tool_call", "steered", "interrupted"])
        let third = try reopened.create(title: "Next", instructions: "new", origin: nil, state: .queued)
        XCTAssertEqual(third.number, 3, "numbers stay stable and are not reused after restart")
        XCTAssertEqual(reopened.recoverInterrupted().map(\.number), [], "recovery is idempotent")
    }

    func testConcurrentTaskNumberAllocationIsUnique() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tasks-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let stores = try (0..<3).map { _ in try TaskStore(file: file) }
        let group = DispatchGroup()
        let lock = NSLock()
        var numbers: [Int] = []
        for (index, store) in stores.enumerated() {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                for item in 0..<10 {
                    if let number = try? store.allocateNumber() {
                        lock.lock(); numbers.append(number); lock.unlock()
                    }
                    _ = try? store.create(title: "T\(index)-\(item)", instructions: "i", origin: nil)
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 20), .success)
        XCTAssertEqual(numbers.count, 30)
        XCTAssertEqual(Set(numbers).count, 30)
        XCTAssertEqual(try storeCount(file), 30)
    }

    func testTaskStoreReportsOpenFailureExplicitly() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertThrowsError(try TaskStore(file: dir)) { error in
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testCorruptLegacyMemoryJSONIsNeverMovedOrOverwritten() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacy = dir.appendingPathComponent("Memory.json")
        try Data("not valid json".utf8).write(to: legacy)
        _ = MemoryStore(file: dir.appendingPathComponent("Memory.sqlite"))
        XCTAssertEqual(try String(contentsOf: legacy, encoding: .utf8), "not valid json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path + ".migrated"))
    }

    private func storeCount(_ file: URL) throws -> Int {
        try TaskStore(file: file).all(limit: 1000).count
    }
}
