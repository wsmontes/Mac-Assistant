import Foundation

/// Saved routines, shared by the app (which runs them) and the tool server (where the assistant creates them).
public final class RoutineStore: @unchecked Sendable {
    public let file: URL
    private let lock = NSLock()

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/Routines.json")
    }

    public init(file: URL = RoutineStore.defaultFile) { self.file = file }

    public func all() -> [Routine] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    @discardableResult
    public func add(title: String, prompt: String, schedule: Schedule, now: Date = Date()) throws -> Routine {
        guard schedule.next(after: now) != nil else { throw RoutineError.noFutureRun }
        lock.lock(); defer { lock.unlock() }
        var routines = load()
        let routine = Routine(id: String(UUID().uuidString.prefix(8)).lowercased(), title: title, prompt: prompt,
                              schedule: schedule, enabled: true, created: now, lastRun: nil)
        routines.append(routine)
        try save(routines)
        return routine
    }

    @discardableResult
    public func remove(id: String) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        var routines = load()
        let before = routines.count
        routines.removeAll { $0.id == id }
        try save(routines)
        return routines.count != before
    }

    public func setEnabled(id: String, _ enabled: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        var routines = load()
        guard let index = routines.firstIndex(where: { $0.id == id }) else { return }
        routines[index].enabled = enabled
        try save(routines)
    }

    /// Routines due now. Each is marked as run so it fires once, even if the Mac slept through several occurrences.
    /// One-time routines are disabled after they run.
    public func claimDue(now: Date = Date()) -> [Routine] {
        lock.lock(); defer { lock.unlock() }
        var routines = load()
        var due: [Routine] = []
        for index in routines.indices where routines[index].isDue(now: now) {
            due.append(routines[index])
            routines[index].lastRun = now
            if routines[index].schedule.kind == .once { routines[index].enabled = false }
        }
        if !due.isEmpty { try? save(routines) }
        return due
    }

    private func load() -> [Routine] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([Routine].self, from: data)) ?? []
    }

    private func save(_ routines: [Routine]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(routines).write(to: file, options: .atomic)
    }
}

public enum RoutineError: LocalizedError {
    case noFutureRun
    public var errorDescription: String? { "That schedule has no future run." }
}
