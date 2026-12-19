import Foundation

/// Routine runs and model spend per day. Kept in a file, so restarting the app does not reset a limit.
public final class UsageLog: @unchecked Sendable {
    public struct Day: Codable, Equatable, Sendable {
        public var runs = 0
        /// US dollars, as reported by the engine.
        public var spend = 0.0
    }

    public let file: URL
    private let lock = NSLock()
    static let daysKept = 90

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Usage.json")
    }

    public init(file: URL = UsageLog.defaultFile) { self.file = file }

    public func day(_ date: Date = Date()) -> Day { lock.withLock { load()[Self.key(date)] ?? Day() } }

    /// Spend over the last `days` days, today included.
    public func spend(days: Int, now: Date = Date()) -> Double {
        let all = lock.withLock { load() }
        return (0..<days).reduce(0) { $0 + (all[Self.key(Calendar.current.date(byAdding: .day, value: -$1, to: now) ?? now)]?.spend ?? 0) }
    }

    public func addRun(now: Date = Date()) { change(now) { $0.runs += 1 } }
    public func addSpend(_ amount: Double, now: Date = Date()) { if amount > 0 { change(now) { $0.spend += amount } } }

    /// `limit` in US dollars. 0 means no limit.
    public func limitReached(_ limit: Int, now: Date = Date()) -> Bool { limit > 0 && day(now).spend >= Double(limit) }

    private func change(_ date: Date, _ body: (inout Day) -> Void) {
        lock.withLock {
            var all = load()
            body(&all[Self.key(date), default: Day()])
            for old in all.keys.sorted().dropLast(Self.daysKept) { all[old] = nil }
            Log.attempt(.storage, "Save the usage log") {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(all).write(to: file, options: .atomic)
            }
        }
    }

    private func load() -> [String: Day] { (try? JSONDecoder().decode([String: Day].self, from: Data(contentsOf: file))) ?? [:] }

    private static func key(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
