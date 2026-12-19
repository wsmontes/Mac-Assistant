import Foundation

/// Memory in layers, so the assistant can know a lot while reading little.
///
/// 1. **Core**: a few facts about the user, always in front of the assistant.
/// 2. **Map**: one line per topic (a person, a project, an interest), also always there.
/// 3. **Notes**: the facts of each topic, read when the topic comes up.
/// 4. **Archive**: every conversation, transcript and material in full, found by searching and read page by page.
///
/// Each layer points at the next, so an answer costs only the layers it needs. The facts themselves live in `MemoryStore`, which the
/// user edits and can sync. This file holds how they are organised and the search index. It can be deleted at any time: the app builds it again.
public final class KnowledgeStore: @unchecked Sendable {
    public struct Topic: Identifiable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var summary: String
        public var updated: Date
        public var notes: Int
    }

    public struct Hit: Equatable, Sendable {
        /// Opens the full text with `open`: "topic:…", "note:…", "chat:…", "transcript:…" or "material:…".
        public var ref: String
        public var title: String
        public var excerpt: String
        public var date: Date?
        public var score: Double
    }

    /// One thing worth finding later: a conversation, a transcript or a material.
    public struct Source: Sendable {
        public var ref: String
        public var title: String
        public var text: String
        public var date: Date
        public init(ref: String, title: String, text: String, date: Date) { self.ref = ref; self.title = title; self.text = text; self.date = date }
    }

    private let database: SQLiteConnection
    public let memory: MemoryStore
    static let passageLength = 1200

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Knowledge.sqlite")
    }

    public init(file: URL = KnowledgeStore.defaultFile, memory: MemoryStore = MemoryStore()) throws {
        self.memory = memory
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        database = try SQLiteConnection(file: file)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        for sql in [
            "CREATE TABLE IF NOT EXISTS topics (id TEXT PRIMARY KEY, name TEXT NOT NULL, summary TEXT NOT NULL, updated REAL NOT NULL)",
            "CREATE TABLE IF NOT EXISTS placement (note TEXT PRIMARY KEY, topic TEXT, core INTEGER NOT NULL DEFAULT 0, replaced INTEGER NOT NULL DEFAULT 0, uses INTEGER NOT NULL DEFAULT 0, used REAL)",
            "CREATE TABLE IF NOT EXISTS sources (ref TEXT PRIMARY KEY, title TEXT NOT NULL, date REAL NOT NULL, stamp TEXT NOT NULL)",
            "CREATE VIRTUAL TABLE IF NOT EXISTS passages USING fts5(title, text, ref UNINDEXED, part UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')",
            "CREATE TABLE IF NOT EXISTS state (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
        ] { try database.execute(sql) }
    }

    // MARK: What is always in front of the assistant

    /// Core and map, within a fixed budget. However much is stored, this never grows past `maxCharacters`.
    public func briefing(maxCharacters: Int = 1500) -> String {
        let notes = activeNotes(), places = placements()
        let core = notes.filter { places[$0.id]?.core == true }
        let loose = notes.filter { places[$0.id]?.core != true && places[$0.id]?.topic == nil }
        var text = "", used = 0
        func add(_ line: String, limit: Int) -> Bool {
            guard used + line.count + 1 <= limit else { return false }
            text += (text.isEmpty ? "" : "\n") + line
            used += line.count + 1
            return true
        }
        let map = topics()
        let forFacts = map.isEmpty ? maxCharacters : maxCharacters * 6 / 10
        // Facts not placed yet are the newest ones, so they are shown until they find their topic.
        for note in (core.reversed() + loose.reversed()) where !add("- \(note.text)", limit: forFacts) { break }
        if !map.isEmpty, add("Topics you know more about (memory_open with the ref, or memory_recall):", limit: maxCharacters) {
            for topic in map {
                // Until a topic has its summary, its newest fact speaks for it.
                let about = topic.summary.isEmpty ? notes.last { places[$0.id]?.topic == topic.id }?.text ?? "" : topic.summary
                if !add("- [topic:\(topic.id)] \(topic.name): \(TrailText.firstSentence(about, limit: 110))", limit: maxCharacters) { break }
            }
        }
        return text
    }

    /// What may matter for one message, as pointers and short excerpts. Empty when nothing matches well.
    public func reminder(for message: String, excluding seen: Set<String> = [], maxCharacters: Int = 700) -> (text: String, refs: [String]) {
        // One shared word is a coincidence, so short messages recall nothing.
        guard Self.terms(message).count >= 2 else { return ("", []) }
        var lines: [String] = [], refs: [String] = [], used = 0
        for hit in recall(message, limit: 6) where !seen.contains(hit.ref) && hit.score >= 2 {
            let day = hit.date.map { " (\($0.formatted(.iso8601.year().month().day())))" } ?? ""
            let line = "- [\(hit.ref)] \(hit.title)\(day): \(hit.excerpt.prefix(170))"
            if used + line.count > maxCharacters { break }
            lines.append(line); refs.append(hit.ref); used += line.count + 1
        }
        return (lines.joined(separator: "\n"), refs)
    }

    // MARK: Searching and opening

    /// The best matches from every layer, short. Open one with `open(ref)`.
    public func recall(_ query: String, limit: Int = 8) -> [Hit] {
        let terms = Self.terms(query)
        let places = placements()
        if terms.isEmpty {
            return activeNotes().suffix(limit).reversed().map { Hit(ref: "note:\($0.id)", title: "Note", excerpt: $0.text, date: $0.created, score: 1) }
        }
        var hits: [Hit] = []
        func overlap(_ text: String) -> Double {
            let words = Self.terms(text)
            // The stem counts, so "projetos" finds "projeto".
            return Double(terms.filter { term in words.contains { $0 == term || (term.count > 4 && $0.count > 4 && ($0.hasPrefix(term.dropLast()) || term.hasPrefix($0.dropLast()))) } }.count)
        }
        for topic in topics() {
            let score = overlap(topic.name) * 2 + overlap(topic.summary)
            if score > 0 { hits.append(Hit(ref: "topic:\(topic.id)", title: topic.name, excerpt: TrailText.firstSentence(topic.summary, limit: 200), date: topic.updated, score: score + 0.5)) }
        }
        for note in activeNotes() {
            let score = overlap(note.text + " " + note.tags.joined(separator: " "))
            guard score > 0 else { continue }
            // What proved useful before comes up a little sooner.
            hits.append(Hit(ref: "note:\(note.id)", title: "Note", excerpt: note.text, date: note.created, score: score + 0.8 + min(Double(places[note.id]?.uses ?? 0), 5) * 0.1))
        }
        // Words are quoted, so nothing in a message is read as a search operator.
        let expression = terms.map { "\"\($0)\"" + ($0.count > 4 ? "*" : "") }.joined(separator: " OR ")
        let rows = Log.attempt(.memory, "Search the archive") {
            try database.query("""
                SELECT passages.ref AS ref, passages.title AS title, snippet(passages, 1, '', '', '…', 28) AS excerpt, passages.text AS text, sources.date AS date
                FROM passages JOIN sources ON sources.ref = passages.ref WHERE passages MATCH ? ORDER BY bm25(passages, 3.0, 1.0) LIMIT 40
                """, [.text(expression)])
        } ?? []
        var seen = Set<String>()
        for row in rows where seen.insert(row.string("ref")).inserted {
            let date = Date(timeIntervalSince1970: row.double("date"))
            let age = max(0, Date().timeIntervalSince(date) / 86_400)
            let score = overlap(row.string("title") + " " + row.string("text")) + 0.4 / (1 + age / 30)
            hits.append(Hit(ref: row.string("ref"), title: row.string("title"), excerpt: row.string("excerpt").replacingOccurrences(of: "\n", with: " "), date: date, score: score))
        }
        return Array(hits.sorted { $0.score > $1.score }.prefix(max(0, limit)))
    }

    /// The full text behind a ref, one page at a time. `next` is the page to ask for next, or nil at the end.
    public func open(_ ref: String, page: Int = 1) -> (title: String, text: String, next: Int?)? {
        let parts = ref.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "topic":
            guard let topic = topics().first(where: { $0.id == parts[1] }) else { return nil }
            let places = placements()
            let notes = activeNotes().filter { places[$0.id]?.topic == topic.id }
            notes.forEach { used($0.id) }
            return (topic.name, ([topic.summary] + notes.map { "- [note:\($0.id)] \($0.text)" }).joined(separator: "\n"), nil)
        case "note":
            guard let note = memory.all().first(where: { $0.id == parts[1] }) else { return nil }
            used(note.id)
            return ("Note", note.text, nil)
        default:
            let perPage = 4
            let first = (max(1, page) - 1) * perPage
            guard let rows = try? database.query("SELECT title, text, part FROM passages WHERE ref = ? ORDER BY CAST(part AS INTEGER) LIMIT ? OFFSET ?",
                                                 [.text(ref), .int(Int64(perPage + 1)), .int(Int64(first))]), let title = rows.first?.string("title") else { return nil }
            return (title, rows.prefix(perPage).map { $0.string("text") }.joined(), rows.count > perPage ? max(1, page) + 1 : nil)
        }
    }

    // MARK: The archive

    /// Adds or refreshes one source. Returns false when it was already up to date.
    @discardableResult
    public func index(_ source: Source) throws -> Bool {
        let stamp = "\(Int(source.date.timeIntervalSince1970 * 1000))-\(source.text.utf8.count)"
        if try database.query("SELECT stamp FROM sources WHERE ref = ?", [.text(source.ref)]).first?.string("stamp") == stamp { return false }
        let parts = Self.split(source.text)
        try database.transaction {
            try database.executeUnlockedForTransaction("DELETE FROM passages WHERE ref = ?", [.text(source.ref)])
            for (number, part) in parts.enumerated() {
                try database.executeUnlockedForTransaction("INSERT INTO passages (title, text, ref, part) VALUES (?, ?, ?, ?)", [.text(source.title), .text(part), .text(source.ref), .int(Int64(number))])
            }
            try database.executeUnlockedForTransaction("INSERT OR REPLACE INTO sources (ref, title, date, stamp) VALUES (?, ?, ?, ?)",
                                                      [.text(source.ref), .text(source.title), .double(source.date.timeIntervalSince1970), .text(stamp)])
        }
        return true
    }

    /// Forgets sources that no longer exist, so deleting a conversation really deletes it.
    public func keepOnly(refs: Set<String>, prefix: String) throws {
        for row in try database.query("SELECT ref FROM sources") {
            let ref = row.string("ref")
            guard ref.hasPrefix(prefix), !refs.contains(ref) else { continue }
            try database.execute("DELETE FROM passages WHERE ref = ?", [.text(ref)])
            try database.execute("DELETE FROM sources WHERE ref = ?", [.text(ref)])
        }
    }

    public func counts() -> (notes: Int, topics: Int, sources: Int) {
        (activeNotes().count, topics().count, (try? database.query("SELECT COUNT(*) AS n FROM sources").first?.int("n")) ?? 0)
    }

    static func split(_ text: String) -> [String] {
        var parts: [String] = [], rest = Substring(text)
        while rest.count > passageLength {
            var end = rest.index(rest.startIndex, offsetBy: passageLength)
            // Cut at the end of a line or a word when one is near.
            if let cut = rest[..<end].lastIndex(where: { $0 == "\n" }), rest.distance(from: rest.startIndex, to: cut) > passageLength / 2 { end = rest.index(after: cut) }
            else if let cut = rest[..<end].lastIndex(where: { $0 == " " }), rest.distance(from: rest.startIndex, to: cut) > passageLength / 2 { end = rest.index(after: cut) }
            parts.append(String(rest[..<end]))
            rest = rest[end...]
        }
        if !rest.isEmpty { parts.append(String(rest)) }
        return parts
    }

    // MARK: Topics

    public func topics() -> [Topic] {
        let places = placements(), active = Set(activeNotes().map(\.id))
        var counts: [String: Int] = [:]
        for (note, place) in places where active.contains(note) { if let topic = place.topic { counts[topic, default: 0] += 1 } }
        let rows = (try? database.query("SELECT * FROM topics ORDER BY updated DESC")) ?? []
        return rows.map { Topic(id: $0.string("id"), name: $0.string("name"), summary: $0.string("summary"), updated: Date(timeIntervalSince1970: $0.double("updated")), notes: counts[$0.string("id")] ?? 0) }
    }

    @discardableResult
    public func setTopic(name: String, summary: String? = nil, date: Date = Date()) throws -> String {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        let id = String(MaterialStore.folded(name).replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(40))
        guard !id.isEmpty else { throw MaterialError("A topic needs a name.") }
        let old = try database.query("SELECT summary FROM topics WHERE id = ?", [.text(id)]).first?.string("summary")
        try database.execute("INSERT OR REPLACE INTO topics (id, name, summary, updated) VALUES (?, ?, ?, ?)",
                             [.text(id), .text(name), .text(String((summary ?? old ?? "").prefix(900))), .double(date.timeIntervalSince1970)])
        return id
    }

    public func place(note: String, topic: String?, core: Bool = false) throws {
        try database.execute("INSERT INTO placement (note, topic, core) VALUES (?, ?, ?) ON CONFLICT(note) DO UPDATE SET topic = excluded.topic, core = excluded.core",
                             [.text(note), topic.map { .text($0) } ?? .null, .int(core ? 1 : 0)])
    }

    /// A newer fact took its place. The old one stays in the Memory page, marked, and is no longer used.
    public func replace(note: String) throws {
        try database.execute("INSERT INTO placement (note, replaced) VALUES (?, 1) ON CONFLICT(note) DO UPDATE SET replaced = 1", [.text(note)])
    }

    public struct Placement: Equatable, Sendable { public var topic: String?; public var core: Bool; public var replaced: Bool; public var uses: Int }
    public func placements() -> [String: Placement] {
        let rows = (try? database.query("SELECT * FROM placement")) ?? []
        return Dictionary(rows.map { ($0.string("note"), Placement(topic: $0["topic"]?.string, core: $0.int("core") == 1, replaced: $0.int("replaced") == 1, uses: $0.int("uses"))) }, uniquingKeysWith: { $1 })
    }

    public func activeNotes() -> [MemoryNote] {
        let places = placements()
        return memory.all().filter { places[$0.id]?.replaced != true }
    }

    private func used(_ note: String) {
        try? database.execute("INSERT INTO placement (note, uses, used) VALUES (?, 1, ?) ON CONFLICT(note) DO UPDATE SET uses = uses + 1, used = excluded.used", [.text(note), .double(Date().timeIntervalSince1970)])
    }

    // MARK: State

    public func state(_ key: String) -> String? { (try? database.query("SELECT value FROM state WHERE key = ?", [.text(key)]).first)?.string("value") }
    public func setState(_ key: String, _ value: String) throws { try database.execute("INSERT OR REPLACE INTO state (key, value) VALUES (?, ?)", [.text(key), .text(value)]) }

    /// Words that say something, folded. Frequent words in Portuguese, English and Spanish do not count.
    static func terms(_ text: String) -> [String] {
        var seen = Set<String>()
        return MaterialStore.folded(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count > 2 && !common.contains($0) && seen.insert($0).inserted }.prefix(24).map { $0 }
    }
    private static let common: Set<String> = Set("""
        que para com uma uns umas por mas nao sim dos das nos nas aos como mais menos isso esse essa este esta isto aqui ali onde quando quem qual quais ser sao foi era ter tem tinha pode \
        posso quero queria preciso voce voces ele ela eles elas meu minha meus minhas seu sua seus suas sobre entre ate sem tambem ja muito pouco tudo todo toda todos todas algo fazer faz faca \
        the and for with you your are was were this that these those from have has had not but can could would should will what when where who which how why all any some into about than then them \
        they there here just make does did get got want need please los las una unos del pero muy hay como para
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
