import AVFoundation
import Foundation
import Speech

public enum AppleSpeechError: LocalizedError {
    case unavailable
    case unsupportedLocale(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Apple's on-device transcription requires macOS 26 or later."
        case .unsupportedLocale(let id): "Apple transcription does not support the language \"\(id)\"."
        }
    }
}

/// Uses the macOS 26 SpeechAnalyzer / SpeechTranscriber, which runs on-device.
public struct AppleSpeechTranscriber: Sendable {
    public init() {}

    public static var isAvailable: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// - Parameter language: ISO code such as "pt" or "en". `nil` uses the system language,
    ///   because Apple's engine has no automatic language detection.
    /// `contextualStrings` are words and phrases the recognizer should expect, such as a wake phrase. They make short,
    /// unusual utterances ("Oi Mac") far more likely to be heard at all.
    public func transcribe(fileURL: URL, language: String?, contextualStrings: [String] = []) async throws -> [Segment] {
        guard #available(macOS 26.0, *) else { throw AppleSpeechError.unavailable }
        return try await run(fileURL: fileURL, language: language, contextualStrings: contextualStrings)
    }

    @available(macOS 26.0, *)
    private func run(fileURL: URL, language: String?, contextualStrings: [String]) async throws -> [Segment] {
        let requested = language.map { Locale(identifier: $0) } ?? Locale.current
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw AppleSpeechError.unsupportedLocale(requested.identifier)
        }

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )

        // Downloads the language assets the first time; the system manages them afterwards.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }

        let audioURL = try await AudioExtractor.extractAudio(from: fileURL)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let audioFile = try AVAudioFile(forReading: audioURL)

        let collector = Task { () -> [Segment] in
            var segments: [Segment] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                segments.append(Segment(
                    start: result.range.start.seconds,
                    end: result.range.end.seconds,
                    text: text
                ))
            }
            return segments
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(context)
        }
        do {
            if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            collector.cancel()
            throw error
        }
        return try await collector.value
    }
}
