import Foundation

/// A conversation kept after the app closes: what was said, and the trail of work behind it.
public struct SavedConversation: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case chat, routine, task }
    public struct Line: Codable, Equatable, Sendable {
        /// user, assistant, tool or notice.
        public var kind: String
        public var text: String
        public var status: String?
        public var detail: String?
        public var toolKind: String?

        public init(kind: String, text: String, status: String? = nil, detail: String? = nil, toolKind: String? = nil) {
            self.kind = kind; self.text = text; self.status = status; self.detail = detail; self.toolKind = toolKind
        }
    }

    public var id: UUID
    public var kind: Kind
    public var title: String
    public var created: Date
    public var updated: Date
    public var lines: [Line]
    public var turns: [TrailTurn]

    public init(id: UUID, kind: Kind, title: String, created: Date, updated: Date, lines: [Line], turns: [TrailTurn]) {
        self.id = id; self.kind = kind; self.title = title; self.created = created; self.updated = updated; self.lines = lines; self.turns = turns
    }
}

/// One row of the history list, without the conversation itself.
public struct ConversationSummary: Equatable, Identifiable, Sendable {
    public var id: UUID
    public var kind: SavedConversation.Kind
    public var title: String
    public var updated: Date
    /// The closing words, or the passage that matches a search.
    public var excerpt: String
}

/// A finished transcription.
public struct SavedTranscript: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var file: URL
    public var created: Date
    public var engine: String
    public var elapsed: Double?
    public var segments: [Segment]
}

/// Conversations and transcripts, in `History.sqlite`. Local only: it is not part of the GitHub sync.
public final class HistoryStore: @unchecked Sendable {
    public let file: URL
    private let database: SQLiteConnection
    static let maximumConversations = 1000

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/History.sqlite")
    }

    public init(file: URL = HistoryStore.defaultFile) throws {
        self.file = file
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        database = try SQLiteConnection(file: file)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try database.execute("""
            CREATE TABLE IF NOT EXISTS conversations (
                id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL, updated REAL NOT NULL,
                excerpt TEXT NOT NULL, words TEXT NOT NULL, body TEXT NOT NULL)
            """)
        try database.execute("CREATE INDEX IF NOT EXISTS conversations_updated ON conversations(updated)")
        try database.execute("CREATE TABLE IF NOT EXISTS transcripts (id TEXT PRIMARY KEY, created REAL NOT NULL, body TEXT NOT NULL)")
    }

    // MARK: Conversations

    public func save(_ conversation: SavedConversation) throws {
        let spoken = conversation.lines.filter { $0.kind == "user" || $0.kind == "assistant" }
        let excerpt = TrailText.firstSentence(spoken.last { $0.kind == "assistant" }?.text ?? "", limit: 160)
        let body = String(decoding: try JSONEncoder().encode(conversation), as: UTF8.self)
        try database.execute("INSERT OR REPLACE INTO conversations (id, kind, title, updated, excerpt, words, body) VALUES (?, ?, ?, ?, ?, ?, ?)", [
            .text(conversation.id.uuidString), .text(conversation.kind.rawValue), .text(conversation.title),
            .double(conversation.updated.timeIntervalSince1970), .text(excerpt), .text(Self.folded(spoken.map(\.text).joined(separator: "\n"))), .text(body),
        ])
        try database.execute("DELETE FROM conversations WHERE id IN (SELECT id FROM conversations ORDER BY updated DESC LIMIT -1 OFFSET ?)",
                             [.int(Int64(Self.maximumConversations))])
    }

    public func conversation(_ id: UUID) -> SavedConversation? {
        guard let row = Log.attempt(.history, "Read a conversation", { try database.query("SELECT body FROM conversations WHERE id = ?", [.text(id.uuidString)]).first }),
              let body = row?.string("body") else { return nil }
        return Log.attempt(.history, "Decode a conversation") { try JSONDecoder().decode(SavedConversation.self, from: Data(body.utf8)) }
    }

    /// Newest first. With a query, only conversations that contain every word of it, in any case and without accents.
    public func conversations(matching query: String = "", limit: Int = 200) -> [ConversationSummary] {
        let words = Self.folded(query).split(whereSeparator: \.isWhitespace).map(String.init)
        let filter = words.isEmpty ? "" : " WHERE " + words.map { _ in "instr(words, ?) > 0" }.joined(separator: " AND ")
        let rows = Log.attempt(.history, "List conversations") {
            try database.query("SELECT id, kind, title, updated, excerpt\(words.isEmpty ? "" : ", words") FROM conversations\(filter) ORDER BY updated DESC LIMIT ?",
                               words.map { .text($0) } + [.int(Int64(limit))])
        } ?? []
        return rows.compactMap { row in
            guard let id = UUID(uuidString: row.string("id")) else { return nil }
            var excerpt = row.string("excerpt")
            if let first = words.first, let passage = Self.passage(around: first, in: row.string("words")) { excerpt = passage }
            return ConversationSummary(id: id, kind: SavedConversation.Kind(rawValue: row.string("kind")) ?? .chat, title: row.string("title"),
                                       updated: Date(timeIntervalSince1970: row.double("updated")), excerpt: excerpt)
        }
    }

    public func deleteConversation(_ id: UUID) throws { try database.execute("DELETE FROM conversations WHERE id = ?", [.text(id.uuidString)]) }
    public func deleteAllConversations() throws { try database.execute("DELETE FROM conversations") }

    // MARK: Transcripts

    public func save(_ transcript: SavedTranscript) throws {
        try database.execute("INSERT OR REPLACE INTO transcripts (id, created, body) VALUES (?, ?, ?)", [
            .text(transcript.id.uuidString), .double(transcript.created.timeIntervalSince1970),
            .text(String(decoding: try JSONEncoder().encode(transcript), as: UTF8.self)),
        ])
    }

    /// Newest first.
    public func transcripts(limit: Int = 200) -> [SavedTranscript] {
        let rows = Log.attempt(.history, "List transcripts") { try database.query("SELECT body FROM transcripts ORDER BY created DESC LIMIT ?", [.int(Int64(limit))]) } ?? []
        return rows.compactMap { try? JSONDecoder().decode(SavedTranscript.self, from: Data($0.string("body").utf8)) }
    }

    public func deleteTranscript(_ id: UUID) throws { try database.execute("DELETE FROM transcripts WHERE id = ?", [.text(id.uuidString)]) }

    // MARK: Helpers

    static func folded(_ text: String) -> String { text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) }

    private static func passage(around word: String, in text: String) -> String? {
        guard let found = text.range(of: word) else { return nil }
        let from = text.index(found.lowerBound, offsetBy: -50, limitedBy: text.startIndex) ?? text.startIndex
        let to = text.index(found.upperBound, offsetBy: 90, limitedBy: text.endIndex) ?? text.endIndex
        return (from > text.startIndex ? "…" : "") + text[from..<to].replacingOccurrences(of: "\n", with: " ") + (to < text.endIndex ? "…" : "")
    }
}
