import Foundation

public struct APIConfig: Equatable, Sendable {
    public var baseURL: URL
    public var model: String
    public var apiKey: String

    public init(baseURL: URL, model: String, apiKey: String) {
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
    }

    public static let defaultBaseURL = URL(string: "https://api.openai.com/v1")!
    public static let knownModels = ["whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe"]
}

public enum APITranscriptionError: LocalizedError {
    case message(String)
    case insecureURL
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .message(let m): m
        case .insecureURL: "The Cloud API address must use https (or be localhost)."
        case .badResponse: "The Cloud API returned a response that could not be read."
        }
    }
}

/// Transcribes through any server that implements OpenAI's `POST /audio/transcriptions`
/// (OpenAI, Groq, local gateways...). Long audio is sent in chunks to stay under upload limits.
public struct APITranscriptionEngine: TranscriptionEngine {
    public let config: APIConfig
    public var chunkSeconds: TimeInterval
    var session: URLSession

    public var displayName: String { "Cloud \(config.model)" }

    public init(config: APIConfig, chunkSeconds: TimeInterval = 600, session: URLSession = .shared) {
        self.config = config
        self.chunkSeconds = chunkSeconds
        self.session = session
    }

    public func transcribe(fileURL: URL, language: String?) async throws -> [Segment] {
        try validate(config.baseURL)
        let total = await AudioExtractor.duration(of: fileURL) ?? 0
        let ranges: [ClosedRange<TimeInterval>?] = total > chunkSeconds
            ? stride(from: 0, to: total, by: chunkSeconds).map { $0...min($0 + chunkSeconds, total) }
            : [nil]

        var segments: [Segment] = []
        for range in ranges {
            let audio = try await AudioExtractor.extractAudio(from: fileURL, range: range)
            defer { try? FileManager.default.removeItem(at: audio) }
            let offset = range?.lowerBound ?? 0
            let length = range.map { $0.upperBound - $0.lowerBound } ?? total
            segments += try await upload(audio, language: language, offset: offset, length: length)
        }
        return segments
    }

    func validate(_ url: URL) throws {
        let local = ["localhost", "127.0.0.1", "::1"].contains(url.host ?? "")
        guard url.scheme == "https" || (url.scheme == "http" && local) else { throw APITranscriptionError.insecureURL }
    }

    private func upload(_ audio: URL, language: String?, offset: TimeInterval, length: TimeInterval) async throws -> [Segment] {
        let boundary = "whispermac-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        let verbose = config.model.hasPrefix("whisper")
        field("model", config.model)
        field("response_format", verbose ? "verbose_json" : "json")
        if verbose { field("timestamp_granularities[]", "segment") }
        if let language { field("language", language) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8))
        body.append(try Data(contentsOf: audio))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: config.baseURL.appendingPathComponent("audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await session.upload(for: request, from: body)
        guard let http = response as? HTTPURLResponse else { throw APITranscriptionError.badResponse }
        let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        guard (200..<300).contains(http.statusCode) else {
            let detail = json?["error"]?["message"]?.string ?? "HTTP \(http.statusCode)"
            throw APITranscriptionError.message("Cloud API: \(detail)")
        }
        guard let json else { throw APITranscriptionError.badResponse }

        if let list = json["segments"]?.array, !list.isEmpty {
            return list.compactMap { item in
                guard let text = item["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
                return Segment(start: offset + (item["start"]?.double ?? 0), end: offset + (item["end"]?.double ?? 0), text: text)
            }
        }
        guard let text = json["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) else { throw APITranscriptionError.badResponse }
        return text.isEmpty ? [] : [Segment(start: offset, end: offset + length, text: text)]
    }
}

extension JSONValue {
    var double: Double? { if case .number(let n) = self { return n }; return nil }
}
