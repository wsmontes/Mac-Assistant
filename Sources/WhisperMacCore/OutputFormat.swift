import Foundation

public enum OutputFormat: String, CaseIterable, Identifiable, Sendable {
    case txt, srt, vtt

    public var id: String { rawValue }
    public var fileExtension: String { rawValue }

    public func render(_ segments: [Segment]) -> String {
        switch self {
        case .txt:
            return segments.map(\.text).joined(separator: "\n") + "\n"
        case .srt:
            return segments.enumerated().map { index, s in
                "\(index + 1)\n\(Self.timestamp(s.start, separator: ",")) --> \(Self.timestamp(s.end, separator: ","))\n\(s.text)\n"
            }.joined(separator: "\n")
        case .vtt:
            let cues = segments.map { s in
                "\(Self.timestamp(s.start, separator: ".")) --> \(Self.timestamp(s.end, separator: "."))\n\(s.text)\n"
            }.joined(separator: "\n")
            return "WEBVTT\n\n" + cues
        }
    }

    public static func timestamp(_ seconds: Double, separator: String) -> String {
        let totalMs = Int((max(0, seconds) * 1000).rounded())
        let h = totalMs / 3_600_000
        let m = (totalMs / 60_000) % 60
        let s = (totalMs / 1000) % 60
        let ms = totalMs % 1000
        return String(format: "%02d:%02d:%02d%@%03d", h, m, s, separator, ms)
    }
}
