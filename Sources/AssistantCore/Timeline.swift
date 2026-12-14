import Foundation

public struct TimelineEntry: Codable, Equatable, Sendable {
    public var timestamp: Date
    public var sender: String?
    public var text: String
    public var attachment: ChatAttachment?
    public var transcript: [Segment]?
    public var transcriptionError: String?
    /// Filled by the optional image description step, which is off by default.
    public var imageDescription: String?

    public var transcriptText: String? {
        guard let transcript, !transcript.isEmpty else { return nil }
        return transcript.map(\.text).joined(separator: " ")
    }

    /// Audio length estimated from the last transcript segment.
    public var mediaDuration: TimeInterval? { transcript?.last?.end }
}

/// A chat with transcripts merged in, ready to export.
public struct Timeline: Codable, Sendable {
    public var title: String
    public var participants: [String]
    public var generatedAt: Date
    public var entries: [TimelineEntry]

    public init(title: String, participants: [String], generatedAt: Date = Date(), entries: [TimelineEntry]) {
        self.title = title
        self.participants = participants
        self.generatedAt = generatedAt
        self.entries = entries
    }

    /// - Parameters:
    ///   - transcripts: keyed by attachment file name.
    ///   - failures: keyed by attachment file name, holds the error message.
    public init(
        chat: WhatsAppChat,
        transcripts: [String: [Segment]] = [:],
        failures: [String: String] = [:],
        descriptions: [String: String] = [:]
    ) {
        let entries = chat.messages.map { message -> TimelineEntry in
            let name = message.attachment?.fileName
            return TimelineEntry(
                timestamp: message.timestamp,
                sender: message.sender,
                text: message.text,
                attachment: message.attachment,
                transcript: name.flatMap { transcripts[$0] },
                transcriptionError: name.flatMap { failures[$0] },
                imageDescription: name.flatMap { descriptions[$0] }
            )
        }
        self.init(title: chat.title, participants: chat.participants, entries: entries)
    }

    public var period: ClosedRange<Date>? {
        guard let first = entries.map(\.timestamp).min(), let last = entries.map(\.timestamp).max() else { return nil }
        return first...last
    }
}
