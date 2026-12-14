import Foundation

/// When a routine runs.
public struct Schedule: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case once, every, daily }
    public var kind: Kind
    /// `once`: the moment to run.
    public var at: Date?
    /// `every`: minutes between runs.
    public var minutes: Int?
    /// `daily`: local time, optionally only on some weekdays (1 = Sunday … 7 = Saturday).
    public var hour: Int?
    public var minute: Int?
    public var weekdays: [Int]?

    public static func once(at date: Date) -> Schedule { Schedule(kind: .once, at: date) }
    public static func every(minutes: Int) -> Schedule { Schedule(kind: .every, minutes: minutes) }
    public static func daily(hour: Int, minute: Int, weekdays: [Int]? = nil) -> Schedule {
        Schedule(kind: .daily, hour: hour, minute: minute, weekdays: weekdays)
    }

    /// The first run strictly after `date`, or nil when there is none.
    public func next(after date: Date, calendar: Calendar = .current) -> Date? {
        switch kind {
        case .once:
            guard let at, at > date else { return nil }
            return at
        case .every:
            guard let minutes, minutes > 0 else { return nil }
            return date.addingTimeInterval(Double(minutes) * 60)
        case .daily:
            guard let hour, let minute, (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
            var components = DateComponents()
            components.hour = hour
            components.minute = minute
            components.second = 0
            var cursor = date
            // At most one week ahead, so a weekday filter always finds a day.
            for _ in 0..<8 {
                guard let candidate = calendar.nextDate(after: cursor, matching: components, matchingPolicy: .nextTime) else { return nil }
                if let weekdays, !weekdays.isEmpty, !weekdays.contains(calendar.component(.weekday, from: candidate)) {
                    cursor = candidate
                    continue
                }
                return candidate
            }
            return nil
        }
    }

    public var summary: String {
        switch kind {
        case .once: return "once at \(at.map { ISO8601DateFormatter().string(from: $0) } ?? "?")"
        case .every: return "every \(minutes ?? 0) min"
        case .daily:
            let time = String(format: "%02d:%02d", hour ?? 0, minute ?? 0)
            return weekdays?.isEmpty == false ? "daily at \(time) on weekdays \(weekdays!.map(String.init).joined(separator: ","))" : "daily at \(time)"
        }
    }
}

/// Something the assistant does on its own: at the scheduled time the app sends `prompt` to the assistant.
public struct Routine: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var prompt: String
    public var schedule: Schedule
    public var enabled: Bool
    public var created: Date
    public var lastRun: Date?

    /// True when a run was scheduled after the last run (or creation) and is not done yet.
    public func isDue(now: Date, calendar: Calendar = .current) -> Bool {
        guard enabled, let next = schedule.next(after: lastRun ?? created, calendar: calendar) else { return false }
        return next <= now
    }
}
