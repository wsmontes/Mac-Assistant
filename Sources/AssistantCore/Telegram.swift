import Foundation

public struct TelegramUpdate: Decodable {
    public let update_id: Int64
    private let message: Message?
    public struct Audio: Decodable, Sendable {
        public let file_id: String
        public let file_size: Int64?
    }
    private struct Message: Decodable {
        struct Sender: Decodable { let id: Int64; let is_bot: Bool }
        struct Chat: Decodable { let id: Int64; let type: String }
        let from: Sender?
        let chat: Chat
        let date: TimeInterval
        let text: String?
        let voice: Audio?
        let audio: Audio?
        let forward_origin: [String: JSONValue]?
        let via_bot: [String: JSONValue]?
    }

    public func incoming(owner: Int64?, code: String?, now: Date = Date()) -> (id: Int64, text: String, audio: Audio?)? {
        guard let m = message, let sender = m.from, !sender.is_bot,
              m.chat.type == "private", m.chat.id == sender.id,
              m.forward_origin == nil, m.via_bot == nil,
              (-30...300).contains(now.timeIntervalSince1970 - m.date) else { return nil }
        if let owner, owner != sender.id { return nil }
        if owner != nil, let audio = m.voice ?? m.audio, !audio.file_id.isEmpty {
            return (sender.id, "", audio)
        }
        guard let text = m.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if owner == nil {
            guard let code, !code.isEmpty, text == "/start " + code else { return nil }
        }
        return (sender.id, text, nil)
    }

    public static func chunks(_ text: String) -> [String] {
        var result = [String]()
        var part = ""
        var length = 0
        for scalar in text.unicodeScalars {
            if length + scalar.utf16.count > 4000 {
                result.append(part)
                part = ""
                length = 0
            }
            part.unicodeScalars.append(scalar)
            length += scalar.utf16.count
        }
        if !part.isEmpty { result.append(part) }
        return result
    }
}

public enum TelegramAudio {
    public enum Failure: Error { case missingDecoder, invalidAudio, tooLarge }

    /// Telegram voice notes use Ogg/Opus, which AVAudioFile cannot open on all Macs.
    public static func withWAV<T>(_ data: Data, use: (URL) async throws -> T) async throws -> T {
        let fm = FileManager.default
        guard let decoder = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: fm.isExecutableFile) else {
            throw Failure.missingDecoder
        }
        try Task.checkCancellation()
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let input = folder.appendingPathComponent("input")
        let wav = folder.appendingPathComponent("speech.wav")
        try data.write(to: input)
        let handle = try FileHandle(forReadingFrom: input)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: decoder)
        process.arguments = ["-nostdin", "-v", "error", "-protocol_whitelist", "pipe",
                             "-format_whitelist", "ogg,mp3,wav,mov,aac,flac,matroska",
                             "-i", "pipe:0", "-map", "0:a:0", "-ac", "1", "-ar", "16000",
                             "-fs", "120000000", "-c:a", "pcm_s16le", wav.path]
        process.standardInput = handle
        process.standardError = FileHandle.nullDevice
        try process.run()
        try await withTaskCancellationHandler {
            while process.isRunning { try await Task.sleep(for: .milliseconds(80)) }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw Failure.invalidAudio }
        let size = try wav.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size < 120000000 else { throw Failure.tooLarge }
        guard size > 80 else { throw Failure.invalidAudio }
        return try await use(wav)
    }
}
