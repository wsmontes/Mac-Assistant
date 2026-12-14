import Foundation

public struct MemoryNote: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var text: String
    public var tags: [String]
    public var created: Date
}

/// What the assistant remembers about the user between conversations. A JSON file shared by the app and the tool server.
public final class MemoryStore: @unchecked Sendable {
    public let file: URL
    private let lock = NSLock()

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/Memory.json")
    }

    public init(file: URL = MemoryStore.defaultFile) { self.file = file }

    public func all() -> [MemoryNote] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    @discardableResult
    public func remember(_ text: String, tags: [String] = []) throws -> MemoryNote {
        lock.lock(); defer { lock.unlock() }
        var notes = load()
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The same fact twice only refreshes the tags.
        if let index = notes.firstIndex(where: { $0.text.caseInsensitiveCompare(clean) == .orderedSame }) {
            notes[index].tags = Array(Set(notes[index].tags + tags)).sorted()
            try save(notes)
            return notes[index]
        }
        let note = MemoryNote(id: String(UUID().uuidString.prefix(8)).lowercased(), text: clean, tags: tags, created: Date())
        notes.append(note)
        try save(notes)
        return note
    }

    @discardableResult
    public func forget(id: String) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        var notes = load()
        let before = notes.count
        notes.removeAll { $0.id == id }
        try save(notes)
        return notes.count != before
    }

    /// Notes that share words (or a tag) with the query, best first. An empty query returns the newest notes.
    public func search(_ query: String, limit: Int = 10) -> [MemoryNote] {
        let notes = all()
        let words = Self.words(query)
        if words.isEmpty { return Array(notes.suffix(limit).reversed()) }
        return notes
            .map { note -> (MemoryNote, Int) in
                let haystack = Self.words(note.text + " " + note.tags.joined(separator: " "))
                return (note, words.intersection(haystack).count)
            }
            .filter { $0.1 > 0 }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.created > $1.0.created }
            .prefix(limit).map(\.0)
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

    static func words(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return Set(folded.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 2 })
    }

    private func load() -> [MemoryNote] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([MemoryNote].self, from: data)) ?? []
    }

    private func save(_ notes: [MemoryNote]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(notes).write(to: file, options: .atomic)
    }
}
