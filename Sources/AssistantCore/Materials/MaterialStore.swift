import CryptoKit
import Foundation

/// The library of everything the assistant makes.
///
/// The current version of each material is an ordinary file in a folder the user can see (Documents/Mac Assistant), so Finder,
/// Spotlight and every other app can use it. Every version is also kept in the app's own folder, so a change can be undone and a
/// file that disappears can be brought back. Shared by the app and the tool server.
public final class MaterialStore: @unchecked Sendable {
    /// The visible folder.
    public let folder: URL
    /// Index and versions.
    public let support: URL
    private let database: SQLiteConnection
    static let maximumBytes = 50_000_000
    static let extensions: Set<String> = ["html", "htm", "md", "markdown", "txt", "rtf", "csv", "tsv", "json", "svg", "png", "jpg", "jpeg", "gif", "webp", "heic",
                                          "pdf", "docx", "xlsx", "pptx", "key", "pages", "numbers", "ics", "vcf", "mp3", "m4a", "wav", "mp4", "mov", "zip", "srt", "vtt"]

    public static var defaultFolder: URL {
        if let custom = ProcessInfo.processInfo.environment["ASSISTANT_MATERIALS_DIR"], !custom.isEmpty { return URL(fileURLWithPath: custom, isDirectory: true) }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Mac Assistant", isDirectory: true)
    }
    public static var defaultSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Materials", isDirectory: true)
    }

    public init(folder: URL = MaterialStore.defaultFolder, support: URL = MaterialStore.defaultSupport) throws {
        self.folder = folder.standardizedFileURL
        self.support = support.standardizedFileURL
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        database = try SQLiteConnection(file: support.appendingPathComponent("Materials.sqlite"))
        try database.execute("""
            CREATE TABLE IF NOT EXISTS materials (
                id TEXT PRIMARY KEY, title TEXT NOT NULL, summary TEXT NOT NULL, ext TEXT NOT NULL, tags TEXT NOT NULL, sources TEXT NOT NULL,
                path TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL, version INTEGER NOT NULL, width INTEGER, height INTEGER, words TEXT NOT NULL)
            """)
        try database.execute("""
            CREATE TABLE IF NOT EXISTS versions (
                material TEXT NOT NULL, number INTEGER NOT NULL, date REAL NOT NULL, note TEXT NOT NULL, hash TEXT NOT NULL, ext TEXT NOT NULL,
                PRIMARY KEY (material, number))
            """)
    }

    // MARK: Reading

    /// Newest first. With a query, only materials that contain every word of it, in any case and without accents.
    public func all(matching query: String = "", kind: Material.Kind? = nil, limit: Int = 500) -> [Material] {
        let words = Self.folded(query).split(whereSeparator: \.isWhitespace).map(String.init)
        let filter = words.isEmpty ? "" : " WHERE " + words.map { _ in "instr(words, ?) > 0" }.joined(separator: " AND ")
        let rows = Log.attempt(.storage, "List materials") {
            try database.query("SELECT * FROM materials\(filter) ORDER BY updated DESC", words.map { .text($0) })
        } ?? []
        return Array(rows.map(material).filter { kind == nil || $0.kind == kind }.prefix(limit))
    }

    public func material(_ id: String) -> Material? {
        (Log.attempt(.storage, "Read a material") { try database.query("SELECT * FROM materials WHERE id = ?", [.text(id)]).first } ?? nil).map(material)
    }

    public func versions(of id: String) -> [MaterialVersion] {
        let rows = Log.attempt(.storage, "List versions") { try database.query("SELECT * FROM versions WHERE material = ? ORDER BY number DESC", [.text(id)]) } ?? []
        return rows.map {
            MaterialVersion(number: $0.int("number"), date: Date(timeIntervalSince1970: $0.double("date")), note: $0.string("note"),
                            file: versionFile(id, $0.int("number"), $0.string("ext")))
        }
    }

    public func data(_ material: Material, version: Int? = nil) throws -> Data {
        if let version {
            guard let found = versions(of: material.id).first(where: { $0.number == version }) else { throw MaterialError("\(material.id) has no version \(version).") }
            return try Data(contentsOf: found.file)
        }
        if let data = try? Data(contentsOf: material.file) { return data }
        return try Data(contentsOf: versionFile(material.id, material.version, material.fileExtension))
    }

    /// What it says, without markup, for searching, remembering and combining.
    public func plainText(_ material: Material) -> String {
        guard material.isText, let data = try? data(material) else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        switch material.fileExtension {
        case "html", "htm", "svg": return Self.strip(text)
        case "md", "markdown": return Self.strip(MaterialFormats.markdownHTML(text))
        default: return text
        }
    }

    // MARK: Making

    @discardableResult
    public func create(title: String, data: Data, fileExtension: String, summary: String = "", tags: [String] = [], sources: [String] = [],
                       width: Int? = nil, height: Int? = nil, date: Date = Date()) throws -> Material {
        let ext = try Self.check(data, fileExtension)
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MaterialError("A material needs a title.") }
        let id = "m-" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let file = freeFile(for: name, ext)
        let material = Material(id: id, title: name, summary: summary, fileExtension: ext, tags: tags, sources: sources, file: file,
                                created: date, updated: date, version: 1, width: width, height: height)
        try write(data, as: material, note: "", date: date)
        return material
    }

    /// Saves a change as a new version. The earlier ones stay.
    @discardableResult
    public func update(_ id: String, data: Data, fileExtension: String? = nil, note: String = "", title: String? = nil, summary: String? = nil,
                       width: Int? = nil, height: Int? = nil, date: Date = Date()) throws -> Material {
        guard var material = material(id) else { throw MaterialError("No material with id \(id). Use material_list.") }
        let ext = try Self.check(data, fileExtension ?? material.fileExtension)
        keepOutsideChange(&material)
        if hash(of: material.id, material.version) == Self.hash(data), ext == material.fileExtension {
            if title == nil, summary == nil { return material }
        } else { material.version += 1 }
        let old = material.file
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { material.title = title }
        if let summary { material.summary = summary }
        if let width { material.width = width }
        if let height { material.height = height }
        if ext != material.fileExtension || material.title != old.deletingPathExtension().lastPathComponent {
            let wanted = Self.fileName(material.title)
            // A numbered copy keeps its number.
            if ext != material.fileExtension || !old.deletingPathExtension().lastPathComponent.hasPrefix(wanted) { material.file = freeFile(for: material.title, ext) }
        }
        material.fileExtension = ext
        material.updated = date
        try write(data, as: material, note: note, date: date)
        if old != material.file { try? FileManager.default.removeItem(at: old) }
        return material
    }

    public func rename(_ id: String, to title: String) throws {
        guard let material = material(id) else { return }
        try update(id, data: data(material), title: title, date: material.updated)
    }

    /// Goes back to an earlier version, as a new one, so this can be undone too.
    @discardableResult
    public func restore(_ id: String, version: Int) throws -> Material {
        guard let material = material(id), let old = versions(of: id).first(where: { $0.number == version }) else { throw MaterialError("That version does not exist.") }
        return try update(id, data: data(material, version: version), fileExtension: old.file.pathExtension, note: String(localized: "Back to version \(version)"))
    }

    /// Moves the file and its versions to the Trash.
    public func remove(_ id: String) throws {
        guard let material = material(id) else { return }
        let fm = FileManager.default
        if fm.fileExists(atPath: material.file.path) { try fm.trashItem(at: material.file, resultingItemURL: nil) }
        let versions = support.appendingPathComponent("Versions/\(id)", isDirectory: true)
        if fm.fileExists(atPath: versions.path) { try? fm.trashItem(at: versions, resultingItemURL: nil) }
        try database.execute("DELETE FROM materials WHERE id = ?", [.text(id)])
        try database.execute("DELETE FROM versions WHERE material = ?", [.text(id)])
    }

    /// Keeps a page shown to the user. Showing a corrected version of something shown a moment ago makes a new version of it, not a second copy.
    @discardableResult
    public func keep(page html: String, title: String, width: Int?, height: Int?, summary: String = "", date: Date = Date()) throws -> Material {
        let data = Data(html.utf8)
        if let last = all(kind: .page, limit: 50).first(where: { Self.folded($0.title) == Self.folded(title) }), abs(date.timeIntervalSince(last.updated)) < 86_400 {
            return try update(last.id, data: data, width: width, height: height, date: date)
        }
        return try create(title: title, data: data, fileExtension: "html", summary: summary, width: width, height: height, date: date)
    }

    /// Adds a file made elsewhere, unless this exact content is already kept. Returns nil then.
    @discardableResult
    public func adopt(_ file: URL, title: String? = nil) throws -> Material? {
        let data = try Data(contentsOf: file)
        guard !data.isEmpty, !holds(data) else { return nil }
        let name = title ?? file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
        return try create(title: name.prefix(1).uppercased() + name.dropFirst(), data: data, fileExtension: file.pathExtension)
    }

    public func holds(_ data: Data) -> Bool {
        ((try? database.query("SELECT 1 AS found FROM versions WHERE hash = ? LIMIT 1", [.text(Self.hash(data))])) ?? []).isEmpty == false
    }

    // MARK: Care

    public enum Change: Equatable, Sendable { case broughtBack(String), editedOutside(String) }

    /// Compares the library with the visible folder: keeps what the user changed in another app as a version, follows a renamed
    /// file, and brings back one that disappeared.
    public func reconcile() -> [Change] {
        var changes: [Change] = []
        // With nothing kept yet there is nothing to compare, and opening Documents would make macOS ask for permission for no reason.
        guard !all(limit: 1).isEmpty else { return [] }
        let present = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        let known = all()
        let owned = Set(known.map(\.file.lastPathComponent))
        for var material in known {
            if FileManager.default.fileExists(atPath: material.file.path) {
                if keepOutsideChange(&material) { changes.append(.editedOutside(material.title)) }
                continue
            }
            let wanted = hash(of: material.id, material.version)
            if let moved = present.first(where: { !owned.contains($0.lastPathComponent) && $0.pathExtension.lowercased() == material.fileExtension
                && (try? Data(contentsOf: $0)).map(Self.hash) == wanted }) {
                material.file = moved.standardizedFileURL
                material.title = moved.deletingPathExtension().lastPathComponent
                Log.attempt(.storage, "Follow a renamed material") { try save(material) }
            } else if let data = try? Data(contentsOf: versionFile(material.id, material.version, material.fileExtension)),
                      (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
                      (try? data.write(to: material.file, options: .atomic)) != nil {
                changes.append(.broughtBack(material.title))
            }
        }
        return changes
    }

    /// The user edited the file in another app: that is a version too.
    @discardableResult
    private func keepOutsideChange(_ material: inout Material) -> Bool {
        guard let data = try? Data(contentsOf: material.file), let known = hash(of: material.id, material.version), Self.hash(data) != known else { return false }
        material.version += 1
        material.updated = (try? material.file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let changed = material
        return Log.attempt(.storage, "Keep a change made outside", { try write(data, as: changed, note: String(localized: "Edited in another app"), date: changed.updated) }) != nil
    }

    // MARK: Storage

    private func write(_ data: Data, as material: Material, note: String, date: Date) throws {
        let fm = FileManager.default
        let copy = versionFile(material.id, material.version, material.fileExtension)
        try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: copy, options: .atomic)
        do {
            try fm.createDirectory(at: material.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? Data(contentsOf: material.file)) != data { try data.write(to: material.file, options: .atomic) }
        } catch { throw MaterialError("Could not write in \(folder.path): \(error.localizedDescription)") }
        try database.execute("INSERT OR IGNORE INTO versions (material, number, date, note, hash, ext) VALUES (?, ?, ?, ?, ?, ?)", [
            .text(material.id), .int(Int64(material.version)), .double(date.timeIntervalSince1970), .text(note), .text(Self.hash(data)), .text(material.fileExtension)])
        try save(material)
    }

    private func save(_ material: Material) throws {
        let words = Self.folded([material.title, material.summary, material.tags.joined(separator: " "), String(plainText(material).prefix(200_000))].joined(separator: "\n"))
        try database.execute("INSERT OR REPLACE INTO materials (id, title, summary, ext, tags, sources, path, created, updated, version, width, height, words) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)", [
            .text(material.id), .text(material.title), .text(material.summary), .text(material.fileExtension), .text(Self.join(material.tags)), .text(Self.join(material.sources)),
            .text(material.file.path), .double(material.created.timeIntervalSince1970), .double(material.updated.timeIntervalSince1970), .int(Int64(material.version)),
            material.width.map { .int(Int64($0)) } ?? .null, material.height.map { .int(Int64($0)) } ?? .null, .text(words)])
    }

    private func material(_ row: SQLiteRow) -> Material {
        Material(id: row.string("id"), title: row.string("title"), summary: row.string("summary"), fileExtension: row.string("ext"),
                 tags: Self.split(row.string("tags")), sources: Self.split(row.string("sources")), file: URL(fileURLWithPath: row.string("path")),
                 created: Date(timeIntervalSince1970: row.double("created")), updated: Date(timeIntervalSince1970: row.double("updated")),
                 version: row.int("version", default: 1), width: row["width"]?.int64.map(Int.init), height: row["height"]?.int64.map(Int.init))
    }

    private func versionFile(_ id: String, _ number: Int, _ ext: String) -> URL { support.appendingPathComponent("Versions/\(id)/\(number).\(ext)") }

    private func hash(of id: String, _ version: Int) -> String? {
        (try? database.query("SELECT hash FROM versions WHERE material = ? AND number = ?", [.text(id), .int(Int64(version))]).first)?.string("hash")
    }

    private static func check(_ data: Data, _ fileExtension: String) throws -> String {
        let ext = fileExtension.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard extensions.contains(ext) else { throw MaterialError("Materials cannot be .\(ext) files. Use one of: \(extensions.sorted().joined(separator: ", ")).") }
        guard !data.isEmpty else { throw MaterialError("The content is empty.") }
        guard data.count <= maximumBytes else { throw MaterialError("The content is larger than 50 MB.") }
        return ext
    }

    static func fileName(_ title: String) -> String {
        let clean = title.components(separatedBy: CharacterSet(charactersIn: "/:\\\n\r\t\0")).joined(separator: "-").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return clean.isEmpty ? "Material" : String(clean.prefix(90)).trimmingCharacters(in: .whitespaces)
    }

    /// Never takes the name of something that is already there.
    private func freeFile(for title: String, _ ext: String) -> URL {
        let name = Self.fileName(title)
        var file = folder.appendingPathComponent("\(name).\(ext)"), number = 2
        while FileManager.default.fileExists(atPath: file.path) { file = folder.appendingPathComponent("\(name) \(number).\(ext)"); number += 1 }
        return file
    }

    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func folded(_ text: String) -> String { text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) }
    private static func join(_ items: [String]) -> String { items.map { $0.replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\n") }
    private static func split(_ text: String) -> [String] { text.split(separator: "\n").map(String.init) }

    public static func strip(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "(?is)<(script|style|head)\\b.*?</\\1>", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</(p|div|h[1-6]|li|tr|section|header|text)>|<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (entity, plain) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] { text = text.replacingOccurrences(of: entity, with: plain) }
        text = text.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        return text.replacingOccurrences(of: "\\s*\\n\\s*", with: "\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
