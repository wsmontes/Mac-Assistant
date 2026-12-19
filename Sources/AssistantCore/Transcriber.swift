import Foundation
import WhisperKit

public enum WhisperModel: String, CaseIterable, Identifiable, Sendable {
    case tiny, base, small
    case largeV3Turbo = "large-v3-v20240930_turbo"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .tiny: String(localized: "Tiny (fastest)")
        case .base: "Base"
        case .small: "Small"
        case .largeV3Turbo: String(localized: "Large v3 Turbo (best quality)")
        }
    }

    public var shortName: String {
        switch self {
        case .tiny: "Tiny"
        case .base: "Base"
        case .small: "Small"
        case .largeV3Turbo: "Large v3 Turbo"
        }
    }

    /// Display name with a marker for models that ship inside the app.
    public var menuName: String {
        ModelStore.isBundled(self) ? displayName + " ✓" : displayName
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
        let config: WhisperKitConfig
        if let root = ModelStore.existingRoot(for: model) {
            // Already on disk (bundled in the app or downloaded earlier): no network needed.
            config = WhisperKitConfig(
                modelFolder: ModelStore.modelFolder(for: model, in: root).path,
                tokenizerFolder: root,
                download: false
            )
        } else {
            config = WhisperKitConfig(model: model.rawValue, downloadBase: ModelStore.downloadRoot)
        }
        let pipe = try await WhisperKit(config)
        pipeline = pipe
        loadedModel = model
        return pipe
    }

    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
