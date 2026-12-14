import Foundation

/// A daily window such as "22:00-07:00" during which the assistant stays silent and routines wait.
public enum QuietHours {
    public static func contains(_ date: Date, spec: String, calendar: Calendar = .current) -> Bool {
        let parts = spec.split(separator: "-").map { $0.split(separator: ":").compactMap { Int($0) } }
        guard parts.count == 2, parts.allSatisfy({ $0.count == 2 }) else { return false }
        let start = parts[0][0] * 60 + parts[0][1], end = parts[1][0] * 60 + parts[1][1]
        let now = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        if start == end { return false }
        return start < end ? (start...end).contains(now) && now < end : (now >= start || now < end)
    }
}
