import Foundation

/// Something the assistant made and the user can keep: a page, a document, a table, an image, or any other file.
public struct Material: Identifiable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case page, document, table, image, file

        public init(fileExtension: String) {
            switch fileExtension.lowercased() {
            case "html", "htm": self = .page
            case "md", "markdown", "txt", "rtf", "docx", "pdf": self = .document
            case "csv", "tsv", "xlsx": self = .table
            case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg": self = .image
            default: self = .file
            }
        }
    }

    public var id: String
    public var title: String
    /// One sentence about what is in it, for the list and for the assistant.
    public var summary: String
    public var fileExtension: String
    public var tags: [String]
    /// The materials this one was made from.
    public var sources: [String]
    /// Where the current version lives, for the user to see.
    public var file: URL
    public var created: Date
    public var updated: Date
    public var version: Int
    /// The size it was designed for, when it is a page.
    public var width: Int?
    public var height: Int?

    public var kind: Kind { Kind(fileExtension: fileExtension) }
    /// Kinds whose content is text the assistant and the user can edit.
    public var isText: Bool { ["html", "htm", "md", "markdown", "txt", "csv", "tsv", "svg", "json"].contains(fileExtension) }
}

public struct MaterialVersion: Equatable, Identifiable, Sendable {
    public var number: Int
    public var date: Date
    /// What changed, in a few words.
    public var note: String
    public var file: URL
    public var id: Int { number }
}

public struct MaterialError: LocalizedError {
    let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
