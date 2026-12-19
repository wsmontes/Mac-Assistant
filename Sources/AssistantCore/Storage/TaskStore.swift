import Foundation

public enum TaskStatus: String, Codable, Sendable {
    case queued
    case running
    case waitingForApproval = "waiting_for_approval"
    case finished
    case failed
    case stopped
    /// The app or the Mac went down while the task was running. It is never re-executed automatically.
    case interrupted
}

public struct TaskRecord: Codable, Equatable, Identifiable, Sendable {
    public var number: Int
    public var title: String
    public var instructions: String
    public var origin: String?
    public var state: TaskStatus
    public var result: String
    public var error: String?
    public var createdAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    /// Its conversation in the history, so it can go on with everything it learned.
    public var conversation: UUID? = nil

    public var id: Int { number }
}

public struct TaskEvent: Codable, Equatable, Sendable {
    public var id: Int64
    public var taskNumber: Int
    public var at: Date
    public var kind: String
    public var detail: String
}

/// Transactional task persistence shared by the app and its helpers. Stable numbers survive launches,
/// history is kept after the UI drops a bubble, and a task left `running` by a crash is marked
/// `interrupted` instead of being started again (external actions are never replayed automatically).
public final class TaskStore: @unchecked Sendable {
    public let file: URL
    private let database: SQLiteConnection

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/Tasks.sqlite")
    }

    public init(file: URL = TaskStore.defaultFile) throws {
        self.file = file
        let db = try SQLiteConnection(file: file)
        self.database = db
        try db.transaction {
            try db.executeUnlockedForTransaction("""
                CREATE TABLE IF NOT EXISTS tasks (
                    number INTEGER PRIMARY KEY,
                    title TEXT NOT NULL,
                    instructions TEXT NOT NULL,
                    origin TEXT,
                    state TEXT NOT NULL,
                    result TEXT NOT NULL DEFAULT '',
                    error TEXT,
                    created_at REAL NOT NULL,
                    started_at REAL,
                    finished_at REAL
                )
                """)
            try db.executeUnlockedForTransaction("""
                CREATE TABLE IF NOT EXISTS task_events (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    task_number INTEGER NOT NULL,
                    at REAL NOT NULL,
                    kind TEXT NOT NULL,
                    detail TEXT NOT NULL DEFAULT ''
                )
                """)
            if try !db.queryUnlockedForTransaction("PRAGMA table_info(tasks)").contains(where: { $0.string("name") == "conversation" }) {
                try db.executeUnlockedForTransaction("ALTER TABLE tasks ADD COLUMN conversation TEXT")
            }
            try db.executeUnlockedForTransaction("CREATE INDEX IF NOT EXISTS task_events_task ON task_events(task_number, id)")
            try db.executeUnlockedForTransaction("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        }
    }

    /// Allocates the next stable task number. The value is committed, so a restart never reuses a number.
    public func allocateNumber() throws -> Int {
        try database.withLock {
            try database.transactionLocked {
                let current = try database.queryUnlockedForTransaction("SELECT value FROM meta WHERE key = 'next_number'").first?.string("value")
                let maxNumber = Int(try database.queryUnlockedForTransaction("SELECT COALESCE(MAX(number), 0) AS n FROM tasks").first?.int("n") ?? 0)
                let next = max((Int(current ?? "") ?? 1), maxNumber + 1)
                try database.executeUnlockedForTransaction("INSERT OR REPLACE INTO meta (key, value) VALUES ('next_number', ?)", [.text(String(next + 1))])
                return next
            }
        }
    }

    @discardableResult
    public func create(number: Int? = nil, title: String, instructions: String, origin: String?, state: TaskStatus = .queued, at: Date = Date()) throws -> TaskRecord {
        let taskNumber = try number ?? allocateNumber()
        let record = TaskRecord(number: taskNumber, title: title, instructions: instructions, origin: origin, state: state, result: "", error: nil,
                                createdAt: at, startedAt: nil, finishedAt: nil)
        try database.withLock {
            try database.transactionLocked {
                try database.executeUnlockedForTransaction("""
                    INSERT OR REPLACE INTO tasks (number, title, instructions, origin, state, result, error, created_at, started_at, finished_at)
                    VALUES (?, ?, ?, ?, ?, '', NULL, ?, NULL, NULL)
                    """, [.int(Int64(taskNumber)), .text(title), .text(instructions), origin.map { .text($0) } ?? .null,
                          .text(state.rawValue), .double(at.timeIntervalSince1970)])
                try database.executeUnlockedForTransaction("INSERT INTO task_events (task_number, at, kind, detail) VALUES (?, ?, 'created', ?)",
                                                          [.int(Int64(taskNumber)), .double(at.timeIntervalSince1970), .text(title)])
                try database.executeUnlockedForTransaction("INSERT OR REPLACE INTO meta (key, value) VALUES ('next_number', ?)",
                                                          [.text(String(max(taskNumber + 1, (Int(try database.queryUnlockedForTransaction("SELECT value FROM meta WHERE key = 'next_number'").first?.string("value") ?? "") ?? 1))))])
            }
        }
        return record
    }

    public func updateState(_ number: Int, state: TaskStatus, result: String? = nil, error: String? = nil,
                            startedAt: Date? = nil, finishedAt: Date? = nil, event: String? = nil) throws {
        try database.withLock {
            guard var record = try database.retrying({ try self.recordLocked(number) }) else { return }
            record.state = state
            if let result { record.result = result }
            if let error { record.error = error }
            if let startedAt { record.startedAt = startedAt }
            if let finishedAt { record.finishedAt = finishedAt }
            let finish = finishedAt ?? ([.finished, .failed, .stopped, .interrupted].contains(state) ? Date() : record.finishedAt)
            try database.transactionLocked {
                try database.executeUnlockedForTransaction("""
                    UPDATE tasks SET state = ?, result = ?, error = ?, started_at = ?, finished_at = ? WHERE number = ?
                    """, [.text(record.state.rawValue), .text(record.result), record.error.map { .text($0) } ?? .null,
                          record.startedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                          finish.map { .double($0.timeIntervalSince1970) } ?? .null, .int(Int64(number))])
                if let event {
                    try database.executeUnlockedForTransaction("INSERT INTO task_events (task_number, at, kind, detail) VALUES (?, ?, ?, ?)",
                                                              [.int(Int64(number)), .double(Date().timeIntervalSince1970), .text(event), .text(state.rawValue)])
                }
            }
        }
    }

    public func setConversation(_ number: Int, _ id: UUID) throws {
        try database.execute("UPDATE tasks SET conversation = ? WHERE number = ?", [.text(id.uuidString), .int(Int64(number))])
    }

    /// Forgets a task and its events. Its number is never used again.
    public func delete(_ number: Int) throws {
        try database.transaction {
            try database.executeUnlockedForTransaction("DELETE FROM tasks WHERE number = ?", [.int(Int64(number))])
            try database.executeUnlockedForTransaction("DELETE FROM task_events WHERE task_number = ?", [.int(Int64(number))])
        }
    }

    /// How often something happened to a task since a moment, such as starting again by itself.
    public func count(of kind: String, for number: Int, since: Date) -> Int {
        (try? database.query("SELECT COUNT(*) AS n FROM task_events WHERE task_number = ? AND kind = ? AND at > ?",
                             [.int(Int64(number)), .text(kind), .double(since.timeIntervalSince1970)]).first?.int("n")) ?? 0
    }

    public func updateInstructions(_ number: Int, instructions: String, event: String = "steered") throws {
        try database.withLock {
            try database.transactionLocked {
                try database.executeUnlockedForTransaction("UPDATE tasks SET instructions = ? WHERE number = ?", [.text(instructions), .int(Int64(number))])
                try database.executeUnlockedForTransaction("INSERT INTO task_events (task_number, at, kind, detail) VALUES (?, ?, ?, ?)",
                                                          [.int(Int64(number)), .double(Date().timeIntervalSince1970), .text(event), .text(String(instructions.prefix(500)))])
            }
        }
    }

    public func appendEvent(_ number: Int, kind: String, detail: String = "") throws {
        try database.withLock {
            try database.transactionLocked {
                try database.executeUnlockedForTransaction("INSERT INTO task_events (task_number, at, kind, detail) VALUES (?, ?, ?, ?)",
                                                          [.int(Int64(number)), .double(Date().timeIntervalSince1970), .text(kind), .text(detail)])
            }
        }
    }

    public func record(_ number: Int) -> TaskRecord? {
        database.withLock { try? database.retrying { try recordLocked(number) } }
    }

    private func recordLocked(_ number: Int) throws -> TaskRecord? {
        try database.queryUnlockedForTransaction("SELECT * FROM tasks WHERE number = ?", [.int(Int64(number))]).first.flatMap(Self.record(from:))
    }

    /// Newest first, so the UI can show recent work while old history stays queryable.
    public func all(limit: Int = 100) -> [TaskRecord] {
        database.withLock {
            (try? database.retrying {
                try database.queryUnlockedForTransaction("SELECT * FROM tasks ORDER BY number DESC LIMIT ?", [.int(Int64(max(0, limit)))])
            })?.compactMap(Self.record(from:)) ?? []
        }
    }

    public func queued() -> [TaskRecord] {
        database.withLock {
            (try? database.retrying {
                try database.queryUnlockedForTransaction("SELECT * FROM tasks WHERE state = 'queued' ORDER BY created_at ASC, number ASC")
            })?.compactMap(Self.record(from:)) ?? []
        }
    }

    public func events(for number: Int, limit: Int = 100) -> [TaskEvent] {
        database.withLock {
            (try? database.retrying {
                try database.queryUnlockedForTransaction("SELECT id, task_number, at, kind, detail FROM task_events WHERE task_number = ? ORDER BY id ASC LIMIT ?",
                                                         [.int(Int64(number)), .int(Int64(max(0, limit)))])
            })?.compactMap { row in
                    TaskEvent(id: row["id"]?.int64 ?? 0, taskNumber: row["task_number"]?.int64.map(Int.init) ?? 0,
                              at: Date(timeIntervalSince1970: row["at"]?.double ?? 0),
                              kind: row["kind"]?.string ?? "", detail: row["detail"]?.string ?? "")
                } ?? []
        }
    }

    /// Call once when the app starts. Tasks that were running when it stopped become `interrupted`
    /// and keep their events; they are not restarted. Queued tasks never ran, so they stay queued.
    @discardableResult
    public func recoverInterrupted(at: Date = Date()) -> [TaskRecord] {
        database.withLock {
            let interrupted = ((try? database.retrying {
                try database.queryUnlockedForTransaction("SELECT * FROM tasks WHERE state = 'running' OR state = 'waiting_for_approval'")
            }) ?? []).compactMap(Self.record(from:))
            guard !interrupted.isEmpty else { return [] }
            try? database.transactionLocked {
                for task in interrupted {
                    try database.executeUnlockedForTransaction("UPDATE tasks SET state = 'interrupted', error = ?, finished_at = ? WHERE number = ?",
                                                              [.text("Recovered after the app stopped while the task was running."),
                                                               .double(at.timeIntervalSince1970), .int(Int64(task.number))])
                    try database.executeUnlockedForTransaction("INSERT INTO task_events (task_number, at, kind, detail) VALUES (?, ?, 'interrupted', ?)",
                                                              [.int(Int64(task.number)), .double(at.timeIntervalSince1970),
                                                               .text("App stopped while task was running; not replayed automatically.")])
                }
            }
            return interrupted.map { task in
                var copy = task
                copy.state = .interrupted
                copy.error = "Recovered after the app stopped while the task was running."
                copy.finishedAt = at
                return copy
            }
        }
    }

    private static func record(from row: SQLiteRow) -> TaskRecord? {
        guard let number = row["number"]?.int64.map(Int.init), let title = row["title"]?.string, let instructions = row["instructions"]?.string else { return nil }
        let state = TaskStatus(rawValue: row["state"]?.string ?? "") ?? .queued
        return TaskRecord(number: number, title: title, instructions: instructions, origin: row["origin"]?.string,
                          state: state, result: row["result"]?.string ?? "", error: row["error"]?.string,
                          createdAt: Date(timeIntervalSince1970: row["created_at"]?.double ?? 0),
                          startedAt: row["started_at"]?.double.map { Date(timeIntervalSince1970: $0) },
                          finishedAt: row["finished_at"]?.double.map { Date(timeIntervalSince1970: $0) },
                          conversation: row["conversation"]?.string.flatMap(UUID.init(uuidString:)))
    }
}
