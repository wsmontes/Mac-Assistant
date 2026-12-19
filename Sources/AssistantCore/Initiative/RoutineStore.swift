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

    /// The next routine to run, or nil. It stays due until `finish`, so closing the app halfway does not lose it. Several missed
    /// occurrences count as one.
    public func nextDue(now: Date = Date()) -> Routine? {
        all().filter { $0.isDue(now: now) && ($0.lastAttempt.map { now.timeIntervalSince($0) >= Routine.retryDelay } ?? true) }
            .min { ($0.lastAttempt ?? .distantPast, $0.created) < ($1.lastAttempt ?? .distantPast, $1.created) }
    }

    /// Notes that a run begins. False when it was already tried too often: this occurrence is then given up.
    public func begin(id: String, now: Date = Date()) throws -> Bool {
        try update(id) { routine in
            guard (routine.attempts ?? 0) < Routine.maximumAttempts else { Self.close(&routine, now); return false }
            routine.attempts = (routine.attempts ?? 0) + 1
            routine.lastAttempt = now
            return true
        } ?? false
    }

    /// Notes that the run ended well, or that this occurrence is skipped. One-time routines are then disabled.
    public func finish(id: String, now: Date = Date()) throws { _ = try update(id) { Self.close(&$0, now); return true } }

    private static func close(_ routine: inout Routine, _ now: Date) {
        routine.lastRun = now
        routine.attempts = nil
        routine.lastAttempt = nil
        if routine.schedule.kind == .once { routine.enabled = false }
    }

    private func update<T>(_ id: String, _ change: (inout Routine) -> T) throws -> T? {
        lock.lock(); defer { lock.unlock() }
        var routines = load()
        guard let index = routines.firstIndex(where: { $0.id == id }) else { return nil }
        let result = change(&routines[index])
        try save(routines)
        return result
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
