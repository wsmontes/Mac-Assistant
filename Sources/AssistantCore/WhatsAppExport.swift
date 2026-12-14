import Foundation

public enum WhatsAppExportError: LocalizedError {
    case notAnExport
    case unzipFailed

    public var errorDescription: String? {
        switch self {
        case .notAnExport: "No WhatsApp chat file (_chat.txt) was found."
        case .unzipFailed: "Could not open the .zip file."
        }
    }
}

/// A WhatsApp "Export chat" package: a folder or a .zip holding the chat text and its media.
public struct WhatsAppExport {
    public let root: URL
    public let chatFile: URL
    /// A temporary folder to delete when finished, set when the export came from a .zip.
    public let temporaryFolder: URL?

    // MARK: Detection

    /// Cheap check used while scanning folders.
    public static func isExport(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        // Folders are matched exactly: the scanner visits subfolders itself, so a parent
        // folder must not be mistaken for the export it contains.
        if isDirectory.boolValue { return locateChat(in: url, depth: 1) != nil }
        guard url.pathExtension.lowercased() == "zip" else { return false }
        return zipEntries(url).contains { isChatFileName(($0 as NSString).lastPathComponent) }
    }

    static func isChatFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard lower.hasSuffix(".txt") else { return false }
        return lower == "_chat.txt" || lower.contains("whatsapp") || lower.hasPrefix("conversa") || lower.hasPrefix("chat")
    }

    static func looksLikeChat(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384), let text = String(data: data, encoding: .utf8) else { return false }
        return text.split(separator: "\n").prefix(20).contains { WhatsAppParser.header(in: WhatsAppParser.clean(String($0))) != nil }
    }

    /// Looks for the chat file in `directory` and, for zips that wrap everything in a folder, one level below.
    static func locateChat(in directory: URL, depth: Int) -> URL? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return nil }
        let texts = items.filter { $0.pathExtension.lowercased() == "txt" }
        if let named = texts.first(where: { $0.lastPathComponent.lowercased() == "_chat.txt" }) { return named }
        if let match = texts.first(where: { isChatFileName($0.lastPathComponent) && looksLikeChat($0) }) { return match }
        if depth < 1 {
            for sub in items where (try? sub.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if let found = locateChat(in: sub, depth: depth + 1) { return found }
            }
        }
        return nil
    }

    // MARK: Opening

    public static func open(_ url: URL) throws -> WhatsAppExport {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            guard let chat = locateChat(in: url, depth: 1) else { throw WhatsAppExportError.notAnExport }
            return WhatsAppExport(root: chat.deletingLastPathComponent(), chatFile: chat, temporaryFolder: nil)
        }

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-assistant-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", url.path, temp.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw WhatsAppExportError.unzipFailed
        }
        guard let chat = locateChat(in: temp, depth: 0) else {
            try? FileManager.default.removeItem(at: temp)
            throw WhatsAppExportError.notAnExport
        }
        return WhatsAppExport(root: chat.deletingLastPathComponent(), chatFile: chat, temporaryFolder: temp)
    }

    public func load(parser: WhatsAppParser = WhatsAppParser()) throws -> WhatsAppChat {
        let data = try Data(contentsOf: chatFile)
        let text = String(decoding: data, as: UTF8.self)
        var files: [String: URL] = [:]
        if let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for case let url as URL in walker where url != chatFile {
                files[url.lastPathComponent.lowercased()] = url
            }
        }
        return parser.parse(text, title: Self.title(for: chatFile, root: root), files: files)
    }

    static func title(for chatFile: URL, root: URL) -> String {
        func stripped(_ value: String) -> String {
            var name = value
            for prefix in ["WhatsApp Chat with ", "WhatsApp Chat - ", "Conversa do WhatsApp com ", "Conversa do WhatsApp - ", "Chat de WhatsApp con ", "WhatsApp Chat"] where name.hasPrefix(prefix) {
                name = String(name.dropFirst(prefix.count))
            }
            return name
        }
        let fromFile = stripped(chatFile.deletingPathExtension().lastPathComponent)
        if !fromFile.isEmpty, fromFile != "_chat" { return fromFile }
        let fromFolder = stripped(root.lastPathComponent)
        return fromFolder.isEmpty ? root.lastPathComponent : fromFolder
    }

    static func zipEntries(_ url: URL) -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-Z1", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}
