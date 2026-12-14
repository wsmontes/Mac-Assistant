import Foundation

public enum AttachmentKind: String, Codable, Sendable {
    case audio, video, image, sticker, document, omitted, other

    static let audioExtensions: Set<String> = ["opus", "ogg", "oga", "m4a", "mp3", "aac", "wav", "amr", "caf", "flac", "aif", "aiff"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "3gp", "mkv", "avi"]
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "heic", "webp"]

    public static func from(fileName: String) -> AttachmentKind {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if audioExtensions.contains(ext) { return .audio }
        if videoExtensions.contains(ext) { return .video }
        if ext == "webp", fileName.uppercased().hasPrefix("STK-") { return .sticker }
        if imageExtensions.contains(ext) { return .image }
        return ext.isEmpty ? .other : .document
    }

    /// Kinds the transcription engines can process.
    public var isTranscribable: Bool { self == .audio || self == .video }
}

public struct ChatAttachment: Codable, Equatable, Sendable {
    /// `nil` when the export was made without media ("<Media omitted>").
    public var fileName: String?
    public var kind: AttachmentKind
    public var fileURL: URL?

    public init(fileName: String?, kind: AttachmentKind, fileURL: URL? = nil) {
        self.fileName = fileName
        self.kind = kind
        self.fileURL = fileURL
    }
}

public struct ChatMessage: Codable, Equatable, Sendable {
    public var timestamp: Date
    /// `nil` for system messages ("Messages are end-to-end encrypted", "X joined", ...).
    public var sender: String?
    public var text: String
    public var attachment: ChatAttachment?

    public var isSystem: Bool { sender == nil }

    public init(timestamp: Date, sender: String?, text: String, attachment: ChatAttachment? = nil) {
        self.timestamp = timestamp
        self.sender = sender
        self.text = text
        self.attachment = attachment
    }
}

public struct WhatsAppChat: Sendable {
    public var title: String
    public var messages: [ChatMessage]

    public init(title: String, messages: [ChatMessage]) {
        self.title = title
        self.messages = messages
    }

    public var participants: [String] {
        var seen = Set<String>()
        return messages.compactMap(\.sender).filter { seen.insert($0).inserted }
    }

    public var attachmentsToTranscribe: [ChatAttachment] {
        messages.compactMap(\.attachment).filter { $0.kind.isTranscribable && $0.fileURL != nil }
    }
}
