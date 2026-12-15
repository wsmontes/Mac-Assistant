import Foundation

/// A candidate window for an observed app, without any image data.
public struct PerceptionWindowCandidate: Equatable, Sendable {
    public var id: UInt32
    public var title: String
    public var width: Double
    public var height: Double

    public init(id: UInt32, title: String, width: Double, height: Double) {
        self.id = id
        self.title = title
        self.width = width
        self.height = height
    }
}

public enum PerceptionWindowSelectionResult: Equatable, Sendable {
    case selected(PerceptionWindowCandidate)
    case notFound
    case ambiguous(Int)
}

/// Conservative window targeting. Never guesses among several windows of an app and never falls back
/// to a personal browser window when the task's target has no unique title/id.
public enum PerceptionWindowSelection {
    public static func choose(_ candidates: [PerceptionWindowCandidate], title: String?) -> PerceptionWindowSelectionResult {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matches: [PerceptionWindowCandidate]
        if trimmed.isEmpty {
            matches = candidates
        } else {
            matches = candidates.filter { $0.title.localizedCaseInsensitiveContains(trimmed) }
        }
        guard !matches.isEmpty else { return .notFound }
        // Multiple windows with no title or with the same matching title are ambiguous:
        // refuse instead of capturing a possibly personal window.
        if matches.count > 1 { return .ambiguous(matches.count) }
        return .selected(matches[0])
    }
}
