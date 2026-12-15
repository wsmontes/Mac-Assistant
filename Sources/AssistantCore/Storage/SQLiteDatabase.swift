import Foundation
import SQLite3

enum SQLiteValue {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)

    var int64: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int64(value)
        case .text(let value): return Int64(value)
        default: return nil
        }
    }

    var double: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        case .text(let value): return Double(value)
        default: return nil
        }
    }

    var string: String? {
        switch self {
        case .text(let value): return value
        default: return nil
        }
    }

    var data: Data? {
        switch self {
        case .blob(let value): return value
        case .text(let value): return Data(value.utf8)
        default: return nil
        }
    }
}

struct SQLiteRow {
    let columns: [String: SQLiteValue]

    subscript(_ name: String) -> SQLiteValue? { columns[name] }
    func string(_ name: String, default fallback: String = "") -> String { columns[name]?.string ?? fallback }
    func int(_ name: String, default fallback: Int = 0) -> Int { columns[name]?.int64.map(Int.init) ?? fallback }
    func double(_ name: String, default fallback: Double = 0) -> Double { columns[name]?.double ?? fallback }
}

enum SQLiteError: LocalizedError {
    case open(String)
    case prepare(String)
    case step(String)
    case busy(String)

    var errorDescription: String? {
        switch self {
        case .open(let message), .prepare(let message), .step(let message), .busy(let message): return message
        }
    }
}

/// Small serialized SQLite wrapper. Every mutation is wrapped in `BEGIN IMMEDIATE` and the connection
/// waits on SQLite's own file locks, so separate processes (app, MCP helper, bridge) can share the file safely.
final class SQLiteConnection: @unchecked Sendable {
    let file: URL
    private var handle: OpaquePointer?
    private let lock = NSLock()
    private let busyTimeoutMilliseconds: Int32

    init(file: URL, busyTimeoutMilliseconds: Int32 = 10_000) throws {
        self.file = file
        self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(file.path, &db, flags, nil)
        guard result == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open \(file.path)"
            if let db { sqlite3_close(db) }
            throw SQLiteError.open(message)
        }
        handle = db
        sqlite3_busy_timeout(db, busyTimeoutMilliseconds)
        try execute("PRAGMA journal_mode=DELETE")
        try execute("PRAGMA synchronous=FULL")
        try execute("PRAGMA foreign_keys=ON")
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func requireHandle() throws -> OpaquePointer {
        guard let handle else { throw SQLiteError.open("The database is closed.") }
        return handle
    }

    private func isBusy(_ code: Int32) -> Bool {
        code == SQLITE_BUSY || code == SQLITE_LOCKED
    }

    /// Retries a read or transaction body while another process holds the write lock.
    func retrying<T>(_ body: () throws -> T) throws -> T {
        try withBusyRetry(body)
    }

    private func withBusyRetry<T>(_ body: () throws -> T) throws -> T {
        let deadline = Date().addingTimeInterval(Double(busyTimeoutMilliseconds) / 1000)
        while true {
            do {
                return try body()
            } catch let error as SQLiteError {
                guard case .busy = error, Date() < deadline else { throw error }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    func execute(_ sql: String, _ values: [SQLiteValue] = []) throws {
        try withLock {
            try withBusyRetry { try executeUnlocked(sql, values) }
        }
    }

    private func executeUnlocked(_ sql: String, _ values: [SQLiteValue]) throws {
        let db = try requireHandle()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLiteError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement, db: db)
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            if result == SQLITE_ROW { continue }
            let message = String(cString: sqlite3_errmsg(db))
            if isBusy(result) { throw SQLiteError.busy(message) }
            throw SQLiteError.step(message)
        }
    }

    func query(_ sql: String, _ values: [SQLiteValue] = []) throws -> [SQLiteRow] {
        try withLock {
            try withBusyRetry { try queryUnlocked(sql, values) }
        }
    }

    private func queryUnlocked(_ sql: String, _ values: [SQLiteValue]) throws -> [SQLiteRow] {
        let db = try requireHandle()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLiteError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement, db: db)
        var rows: [SQLiteRow] = []
        let columnCount = sqlite3_column_count(statement)
        var names: [String] = []
        names.reserveCapacity(Int(columnCount))
        for index in 0..<columnCount {
            names.append(String(cString: sqlite3_column_name(statement, index)))
        }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return rows }
            if result != SQLITE_ROW {
                let message = String(cString: sqlite3_errmsg(db))
                if isBusy(result) { throw SQLiteError.busy(message) }
                throw SQLiteError.step(message)
            }
            var row: [String: SQLiteValue] = [:]
            for index in 0..<columnCount {
                let name = names[Int(index)]
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: row[name] = .int(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT: row[name] = .double(sqlite3_column_double(statement, index))
                case SQLITE_TEXT:
                    if let text = sqlite3_column_text(statement, index) {
                        row[name] = .text(String(cString: text))
                    } else {
                        row[name] = .text("")
                    }
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, index))
                    if let bytes = sqlite3_column_blob(statement, index), count > 0 {
                        row[name] = .blob(Data(bytes: bytes, count: count))
                    } else {
                        row[name] = .blob(Data())
                    }
                default: row[name] = .null
                }
            }
            rows.append(SQLiteRow(columns: row))
        }
    }

    /// Runs `body` in a `BEGIN IMMEDIATE` transaction. Nested calls are not supported.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try withLock {
            try withBusyRetry {
                try executeUnlocked("BEGIN IMMEDIATE", [])
                do {
                    let value = try body()
                    try executeUnlocked("COMMIT", [])
                    return value
                } catch {
                    try? executeUnlocked("ROLLBACK", [])
                    throw error
                }
            }
        }
    }

    /// Raw transaction body that assumes the caller already holds `withLock` (for read-modify-write sequences).
    func transactionLocked<T>(_ body: () throws -> T) throws -> T {
        try withBusyRetry {
            try executeUnlocked("BEGIN IMMEDIATE", [])
            do {
                let value = try body()
                try executeUnlocked("COMMIT", [])
                return value
            } catch {
                try? executeUnlocked("ROLLBACK", [])
                throw error
            }
        }
    }

    func executeUnlockedForTransaction(_ sql: String, _ values: [SQLiteValue] = []) throws {
        try executeUnlocked(sql, values)
    }

    func queryUnlockedForTransaction(_ sql: String, _ values: [SQLiteValue] = []) throws -> [SQLiteRow] {
        try queryUnlocked(sql, values)
    }

    private func bind(_ values: [SQLiteValue], to statement: OpaquePointer, db: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .null: result = sqlite3_bind_null(statement, index)
            case .int(let number): result = sqlite3_bind_int64(statement, index, number)
            case .double(let number): result = sqlite3_bind_double(statement, index, number)
            case .text(let text): result = sqlite3_bind_text(statement, index, text, -1, transient)
            case .blob(let data):
                result = data.withUnsafeBytes { buffer in
                    sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(data.count), transient)
                }
            }
            guard result == SQLITE_OK else { throw SQLiteError.prepare(String(cString: sqlite3_errmsg(db))) }
        }
    }

    static func isSQLiteFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let prefix = (try? handle.read(upToCount: 16)) ?? Data()
        return prefix == Data("SQLite format 3\0".utf8)
    }

    /// Consistent snapshot copy using SQLite's online backup API, safe while another process is writing.
    static func backup(from source: URL, to target: URL) throws {
        let fm = FileManager.default
        guard !isSymbolicLink(source) else { throw SQLiteError.open("Refusing to back up a symlink.") }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        var moved = false
        defer { if !moved { try? fm.removeItem(at: temp) } }

        var sourceDB: OpaquePointer?
        guard sqlite3_open_v2(source.path, &sourceDB, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let sourceDB else {
            let message = sourceDB.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open \(source.path)"
            if let sourceDB { sqlite3_close(sourceDB) }
            throw SQLiteError.open(message)
        }
        var sourceClosed = false
        defer { if !sourceClosed { sqlite3_close(sourceDB) } }

        var targetDB: OpaquePointer?
        guard sqlite3_open_v2(temp.path, &targetDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let targetDB else {
            let message = targetDB.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open backup target."
            if let targetDB { sqlite3_close(targetDB) }
            throw SQLiteError.open(message)
        }
        var targetClosed = false
        defer { if !targetClosed { sqlite3_close(targetDB) } }
        sqlite3_busy_timeout(sourceDB, 10_000)
        sqlite3_busy_timeout(targetDB, 10_000)

        guard let backup = sqlite3_backup_init(targetDB, "main", sourceDB, "main") else {
            throw SQLiteError.open(String(cString: sqlite3_errmsg(targetDB)))
        }
        let deadline = Date().addingTimeInterval(10)
        while true {
            let result = sqlite3_backup_step(backup, -1)
            if result == SQLITE_DONE { break }
            if result == SQLITE_OK || result == SQLITE_BUSY || result == SQLITE_LOCKED {
                if Date() >= deadline {
                    sqlite3_backup_finish(backup)
                    throw SQLiteError.busy("SQLite backup timed out.")
                }
                continue
            }
            let message = String(cString: sqlite3_errmsg(targetDB))
            sqlite3_backup_finish(backup)
            throw SQLiteError.step(message)
        }
        sqlite3_backup_finish(backup)
        sqlite3_close(targetDB)
        targetClosed = true
        sqlite3_close(sourceDB)
        sourceClosed = true
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: target)
        }
        moved = true
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }
}
