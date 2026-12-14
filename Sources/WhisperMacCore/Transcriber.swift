import Foundation
import WhisperKit

public enum WhisperModel: String, CaseIterable, Identifiable, Sendable {
    case tiny, base, small
    case largeV3Turbo = "large-v3-v20240930_turbo"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .tiny: "Tiny (fastest)"
        case .base: "Base"
        case .small: "Small"
        case .largeV3Turbo: "Large v3 Turbo (best quality)"
        }
    }
}

/// Wraps WhisperKit. Models are downloaded on first use and then run fully offline.
public actor Transcriber {
    private var pipeline: WhisperKit?
    private var loadedModel: WhisperModel?

    public init() {}

    /// - Parameter language: ISO code such as "pt" or "en". `nil` means auto-detect.
    public func transcribe(
        fileURL: URL,
        model: WhisperModel,
        language: String?
    ) async throws -> [Segment] {
        let pipe = try await loadPipeline(model)

        // Audio is extracted with AVFoundation, so any audio or video format macOS reads works.
        let audioURL = try await AudioExtractor.extractAudio(from: fileURL)
        defer { if audioURL != fileURL { try? FileManager.default.removeItem(at: audioURL) } }

        var options = DecodingOptions()
        options.language = language
        options.detectLanguage = language == nil
        options.wordTimestamps = false

        let results = try await pipe.transcribe(audioPath: audioURL.path, decodeOptions: options)
        return results.flatMap(\.segments).compactMap { seg in
            let text = Self.clean(seg.text)
            guard !text.isEmpty else { return nil }
            return Segment(start: Double(seg.start), end: Double(seg.end), text: text)
        }
    }

    private func loadPipeline(_ model: WhisperModel) async throws -> WhisperKit {
        if let pipeline, loadedModel == model { return pipeline }
        let pipe = try await WhisperKit(WhisperKitConfig(model: model.rawValue))
        pipeline = pipe
        loadedModel = model
        return pipe
    }

    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
