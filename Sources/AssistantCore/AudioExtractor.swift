import AVFoundation

enum AudioExtractorError: LocalizedError {
    case noAudioTrack
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAudioTrack: "The file has no audio track."
        case .exportFailed(let reason): "Could not read audio: \(reason)"
        }
    }
}

enum AudioExtractor {
    /// Exports the audio track of any AVFoundation-readable file to a temporary m4a.
    static func duration(of url: URL) async -> TimeInterval? {
        let seconds = try? await AVURLAsset(url: url).load(.duration).seconds
        return seconds.flatMap { $0.isFinite ? $0 : nil }
    }

    /// - Parameter range: seconds to keep. `nil` exports the whole file.
    static func extractAudio(from url: URL, range: ClosedRange<TimeInterval>? = nil) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
            throw AudioExtractorError.noAudioTrack
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioExtractorError.exportFailed("export session unavailable")
        }
        if let range {
            session.timeRange = CMTimeRange(
                start: CMTime(seconds: range.lowerBound, preferredTimescale: 600),
                end: CMTime(seconds: range.upperBound, preferredTimescale: 600)
            )
        }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-assistant-\(UUID().uuidString).m4a")
        do {
            try await session.export(to: out, as: .m4a)
        } catch {
            throw AudioExtractorError.exportFailed(error.localizedDescription)
        }
        return out
    }
}
