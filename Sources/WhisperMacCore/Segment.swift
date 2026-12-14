import Foundation

/// A transcribed piece of text with its time range in seconds.
public struct Segment: Equatable, Sendable, Codable {
    public var start: Double
    public var end: Double
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}
