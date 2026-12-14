import Foundation

/// The extension point for anything that turns a media file into timed text.
/// Add a new engine (local LLM, cloud API, ...) by conforming to this protocol
/// and registering it in `EngineID` and `Engines.make`.
public protocol TranscriptionEngine: Sendable {
    var displayName: String { get }
    func transcribe(fileURL: URL, language: String?) async throws -> [Segment]
}

public struct AppleEngine: TranscriptionEngine {
    public let displayName = "Apple"
    public init() {}
    public func transcribe(fileURL: URL, language: String?) async throws -> [Segment] {
        try await AppleSpeechTranscriber().transcribe(fileURL: fileURL, language: language)
    }
}

public struct WhisperEngine: TranscriptionEngine {
    /// One shared instance so the loaded model stays in memory between jobs.
    private static let shared = Transcriber()
    public let model: WhisperModel
    public var displayName: String { "Whisper \(model.shortName)" }

    public init(model: WhisperModel) { self.model = model }

    public func transcribe(fileURL: URL, language: String?) async throws -> [Segment] {
        try await Self.shared.transcribe(fileURL: fileURL, model: model, language: language)
    }
}

public enum EngineID: String, CaseIterable, Identifiable, Sendable {
    case apple, whisper

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .apple: "Apple (built-in)"
        case .whisper: "Whisper"
        }
    }
    public var isAvailable: Bool {
        self == .apple ? AppleSpeechTranscriber.isAvailable : true
    }
}

public struct TranscriptionLanguage: Identifiable, Hashable, Sendable {
    public let code: String
    public let name: String
    public var id: String { code }

    public static let auto = "auto"
    public static let all: [TranscriptionLanguage] = [
        .init(code: auto, name: "Auto-detect"),
        .init(code: "pt", name: "Português"),
        .init(code: "en", name: "English"),
        .init(code: "es", name: "Español"),
        .init(code: "fr", name: "Français"),
        .init(code: "de", name: "Deutsch"),
        .init(code: "it", name: "Italiano"),
        .init(code: "ja", name: "日本語"),
        .init(code: "zh", name: "中文"),
    ]
}

public struct TranscriptionSettings: Equatable, Sendable {
    public var engine: EngineID
    public var model: WhisperModel
    public var language: String

    public init(engine: EngineID, model: WhisperModel, language: String) {
        self.engine = engine
        self.model = model
        self.language = language
    }

    /// `nil` means auto-detect.
    public var languageCode: String? { language == TranscriptionLanguage.auto ? nil : language }
}

public enum Engines {
    public static func make(_ settings: TranscriptionSettings) -> TranscriptionEngine {
        switch settings.engine {
        case .apple: AppleEngine()
        case .whisper: WhisperEngine(model: settings.model)
        }
    }
}
