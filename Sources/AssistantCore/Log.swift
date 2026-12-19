import Foundation
import os

/// Failures that used to disappear. Read them with:
/// /usr/bin/log show --last 1h --predicate 'subsystem == "com.wsmontes.mac-assistant"'
public enum Log {
    public enum Area: String, Sendable { case agent, tasks, routines, history, sync, extensions, updates, storage, memory, monitors }

    public static func error(_ area: Area, _ message: String) { Logger(subsystem: "com.wsmontes.mac-assistant", category: area.rawValue).error("\(message, privacy: .public)") }
    public static func info(_ area: Area, _ message: String) { Logger(subsystem: "com.wsmontes.mac-assistant", category: area.rawValue).info("\(message, privacy: .public)") }

    /// Runs something whose failure the caller can live without, and writes the failure down.
    @discardableResult
    public static func attempt<T>(_ area: Area, _ what: String, _ body: () throws -> T) -> T? {
        do { return try body() } catch {
            Log.error(area, "\(what): \(error.localizedDescription)")
            return nil
        }
    }
}
