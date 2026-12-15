import Foundation

public struct MemoryNote: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var text: String
    public var tags: [String]
    public var created: Date
    /// Who saved the note: "app", "conductor", "assistant", "agent:codex", or "legacy" after migrating Memory.json.
    public var origin: String

    public init(id: String, text: String, tags: [String], created: Date, origin: String = "app") {
        self.id = id
        self.text = text
        self.tags = tags
        self.created = created
        self.origin = origin
    }

    enum CodingKeys: String, CodingKey { case id, text, tags, created, origin }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        text = try container.decode(String.self, forKey: .text)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        created = try container.decode(Date.self, forKey: .created)
        origin = try container.decodeIfPresent(String.self, forKey: .origin) ?? "legacy"
    }
}

/// What the assistant remembers about the user between conversations. Shared by the app and the tool
/// server through a SQLite database with cross-process transactions. Each operation opens its own
/// connection, so replacing the synced file never leaves a writer on an old inode. An existing
/// `Memory.json` is imported in a committed transaction first and renamed to a `.migrated` backup
/// only after that import succeeds; if migration cannot be confirmed, the original is left untouched.
public final class MemoryStore: @unchecked Sendable {
    public let file: URL

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/Memory.sqlite")
    }

    public init(file: URL = MemoryStore.defaultFile) {
        self.file = file
        let fm = FileManager.default
        let legacySamePath = file.pathExtension.lowercased() == "json"
            && fm.fileExists(atPath: file.path) && !SQLiteConnection.isSQLiteFile(file)
        let siblingJSON = file.deletingLastPathComponent().appendingPathComponent("Memory.json")
        let legacySibling: URL? = (file.lastPathComponent == "Memory.sqlite" && fm.fileExists(atPath: siblingJSON.path)) ? siblingJSON : nil

        var imported: [MemoryNote] = []
        var legacyURL: URL?
        if legacySamePath {
            guard let notes = Self.decodeLegacy(file) else {
                // Unknown/non-JSON content at the database path: do not move or overwrite it.
                return
            }
            imported = notes
            legacyURL = file
        } else if let legacySibling, let notes = Self.decodeLegacy(legacySibling) {
            imported = notes
            legacyURL = legacySibling
        }

        // When the legacy JSON lives at the database path, build and commit the database beside it first.
        let pendingDB: URL? = legacyURL == file
            ? file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).pending-\(UUID().uuidString)")
            : nil
        let dbURL = pendingDB ?? file
        var legacyImported = false

        do {
            let db = try SQLiteConnection(file: dbURL)
            try db.transaction {
                try db.executeUnlockedForTransaction("""
                    CREATE TABLE IF NOT EXISTS memories (
                        id TEXT PRIMARY KEY,
                        text TEXT NOT NULL,
                        tags TEXT NOT NULL DEFAULT '[]',
                        created REAL NOT NULL,
                        origin TEXT NOT NULL DEFAULT ''
                    )
                    """)
                try db.executeUnlockedForTransaction("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
                let migrated = try db.queryUnlockedForTransaction("SELECT value FROM meta WHERE key = 'legacy_migrated'").first?.string("value") == "1"
                if !migrated {
                    for note in imported {
                        try Self.insertOrMerge(note, in: db)
                    }
                    legacyImported = true
                }
                try db.executeUnlockedForTransaction("INSERT OR REPLACE INTO meta (key, value) VALUES ('legacy_migrated', '1')")
            }
        } catch {
            if let pendingDB { try? fm.removeItem(at: pendingDB) }
            return
        }

        // Import committed. Only now archive the original and put the new database in place.
        if let pendingDB, let legacyURL, legacyImported {
            let backup = Self.uniqueBackupURL(for: legacyURL)
            do {
                try fm.moveItem(at: legacyURL, to: backup)
                do {
                    try fm.moveItem(at: pendingDB, to: file)
                } catch {
                    try? fm.moveItem(at: backup, to: legacyURL)
                    try? fm.removeItem(at: pendingDB)
                }
            } catch {
                try? fm.removeItem(at: pendingDB)
            }
        } else if let legacyURL, legacyURL == legacySibling, legacyImported {
            let backup = Self.uniqueBackupURL(for: legacyURL)
            try? fm.moveItem(at: legacyURL, to: backup)
        }
    }

    public func all() -> [MemoryNote] {
        guard let database = try? SQLiteConnection(file: file) else { return [] }
        return (try? database.query("SELECT id, text, tags, created, origin FROM memories ORDER BY created ASC, rowid ASC"))?
            .compactMap(Self.note(from:)) ?? []
    }

    @discardableResult
    public func remember(_ text: String, tags: [String] = [], origin: String = "app") throws -> MemoryNote {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOrigin = Self.cleanOrigin(origin)
        let cleanTags = Array(Set(tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        let database = try SQLiteConnection(file: file)
        return try database.transaction {
            let rows = try database.queryUnlockedForTransaction("SELECT id, text, tags, created, origin FROM memories ORDER BY created ASC, rowid ASC")
            let notes = rows.compactMap(Self.note(from:))
            if let index = notes.firstIndex(where: { $0.text.caseInsensitiveCompare(clean) == .orderedSame }) {
                var note = notes[index]
                note.tags = Array(Set(note.tags + cleanTags)).sorted()
                if note.origin.isEmpty { note.origin = cleanOrigin }
                try database.executeUnlockedForTransaction("UPDATE memories SET tags = ?, origin = ? WHERE id = ?",
                                                          [.text(Self.encodeTags(note.tags)), .text(note.origin), .text(note.id)])
                return note
            }
            let note = MemoryNote(id: String(UUID().uuidString.prefix(12)).lowercased(), text: clean, tags: cleanTags, created: Date(), origin: cleanOrigin)
            try database.executeUnlockedForTransaction("INSERT INTO memories (id, text, tags, created, origin) VALUES (?, ?, ?, ?, ?)",
                                                      [.text(note.id), .text(note.text), .text(Self.encodeTags(note.tags)), .double(note.created.timeIntervalSince1970), .text(note.origin)])
            return note
        }
    }

    @discardableResult
    public func forget(id: String) throws -> Bool {
        let database = try SQLiteConnection(file: file)
        return try database.transaction {
            let before = try database.queryUnlockedForTransaction("SELECT COUNT(*) AS n FROM memories WHERE id = ?", [.text(id)]).first?.int("n") ?? 0
            try database.executeUnlockedForTransaction("DELETE FROM memories WHERE id = ?", [.text(id)])
            return before > 0
        }
    }

    /// Notes that share words (or a tag) with the query, best first. An empty query returns the newest notes.
    public func search(_ query: String, limit: Int = 10) -> [MemoryNote] {
        let notes = all()
        let words = Self.words(query)
        if words.isEmpty { return Array(notes.suffix(max(0, limit)).reversed()) }
        return notes
            .map { note -> (MemoryNote, Int) in
                let haystack = Self.words(note.text + " " + note.tags.joined(separator: " "))
                return (note, words.intersection(haystack).count)
            }
            .filter { $0.1 > 0 }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.created > $1.0.created }
            .prefix(max(0, limit)).map(\.0)
    }

    /// A short block for the system prompt, newest facts first, capped so it costs a fixed number of tokens.
    public func digest(maxCharacters: Int = 1500) -> String {
        var lines: [String] = []
        var used = 0
        for note in all().reversed() {
            let line = "- \(note.text)"
            if used + line.count > maxCharacters { break }
            lines.append(line)
            used += line.count + 1
        }
        return lines.joined(separator: "\n")
    }

    /// Relevant memories for one request, with their provenance, capped for the conductor prompt.
    public func contextBlock(for query: String, limit: Int = 5, maxCharacters: Int = 900) -> String {
        var lines: [String] = []
        var used = 0
        for note in search(query, limit: limit) {
            let source = note.origin.isEmpty ? "" : " [\(note.origin)]"
            let line = "- \(note.text)\(source)"
            if used + line.count > maxCharacters { break }
            lines.append(line)
            used += line.count + 1
        }
        return lines.joined(separator: "\n")
    }

    static func words(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return Set(folded.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 2 })
    }

    static func cleanOrigin(_ origin: String) -> String {
        let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = trimmed.filter { $0.isLetter || $0.isNumber || $0 == ":" || $0 == "-" || $0 == "_" || $0 == " " }
        let cleaned = String(filtered.prefix(48)).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "app" : cleaned
    }

    private static func encodeTags(_ tags: [String]) -> String {
        (try? JSONEncoder().encode(tags)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    private static func note(from row: SQLiteRow) -> MemoryNote? {
        guard let id = row["id"]?.string, let text = row["text"]?.string else { return nil }
        let tags = (row["tags"]?.string ?? "[]").data(using: .utf8).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        let created = Date(timeIntervalSince1970: row["created"]?.double ?? 0)
        let origin = row["origin"]?.string ?? ""
        return MemoryNote(id: id, text: text, tags: tags, created: created, origin: origin.isEmpty ? "legacy" : origin)
    }

    private static func insertOrMerge(_ note: MemoryNote, in db: SQLiteConnection) throws {
        let rows = try db.queryUnlockedForTransaction("SELECT id, text, tags, created, origin FROM memories ORDER BY created ASC, rowid ASC")
        let existing = rows.compactMap(note(from:))
        if let index = existing.firstIndex(where: { $0.text.caseInsensitiveCompare(note.text) == .orderedSame }) {
            var merged = existing[index]
            merged.tags = Array(Set(merged.tags + note.tags)).sorted()
            if merged.origin.isEmpty { merged.origin = note.origin.isEmpty ? "legacy" : note.origin }
            try db.executeUnlockedForTransaction("UPDATE memories SET tags = ?, origin = ? WHERE id = ?",
                                                 [.text(encodeTags(merged.tags)), .text(merged.origin), .text(merged.id)])
            return
        }
        try db.executeUnlockedForTransaction("INSERT OR REPLACE INTO memories (id, text, tags, created, origin) VALUES (?, ?, ?, ?, ?)",
                                             [.text(note.id), .text(note.text), .text(encodeTags(note.tags)),
                                              .double(note.created.timeIntervalSince1970), .text(note.origin.isEmpty ? "legacy" : note.origin)])
    }

    private static func decodeLegacy(_ url: URL) -> [MemoryNote]? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let notes = try? decoder.decode([MemoryNote].self, from: data) { return notes }
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode([MemoryNote].self, from: data)
    }

    private static func uniqueBackupURL(for url: URL) -> URL {
        var candidate = URL(fileURLWithPath: url.path + ".migrated")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = URL(fileURLWithPath: url.path + ".migrated.\(suffix)")
            suffix += 1
        }
        return candidate
    }
}
