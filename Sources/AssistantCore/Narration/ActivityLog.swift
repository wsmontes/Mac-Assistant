import Foundation

/// One thing the assistant did, kept so you can see what happened while you were away.
public struct ActivityEvent: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case action, approval, blocked, finished }

    public var id: UUID
    public var time: Date
    public var kind: Kind
    public var text: String
    public var detail: String?
    public var ok: Bool
    /// "chat", "routine" or "voice".
    public var source: String

    public init(kind: Kind, text: String, detail: String? = nil, ok: Bool = true, source: String = "chat", time: Date = Date()) {
        self.id = UUID()
        self.time = time
        self.kind = kind
        self.text = text
        self.detail = detail
        self.ok = ok
        self.source = source
    }
}

/// An append-only JSON Lines file, trimmed when it grows.
public final class ActivityLog: @unchecked Sendable {
    public let file: URL
    private let lock = NSLock()
    private let maxLines = 3000

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Activity.jsonl")
    }

    public init(file: URL = ActivityLog.defaultFile) { self.file = file }

    public func append(_ event: ActivityEvent) {
        lock.lock(); defer { lock.unlock() }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(event) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data + Data("\n".utf8))
        } else {
            try? (data + Data("\n".utf8)).write(to: file)
        }
        trimIfNeeded()
    }

    /// Newest first.
    public func recent(limit: Int = 200, since: Date? = nil) -> [ActivityEvent] {
        lock.lock(); defer { lock.unlock() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let events = text.split(separator: "\n").compactMap { try? decoder.decode(ActivityEvent.self, from: Data($0.utf8)) }
        return Array(events.filter { since == nil || $0.time >= since! }.suffix(limit).reversed())
    }

    private func trimIfNeeded() {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count > maxLines else { return }
        try? (lines.suffix(maxLines / 2).joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}
