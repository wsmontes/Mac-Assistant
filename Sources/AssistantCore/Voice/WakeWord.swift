import Foundation

/// Decides whether a transcribed utterance was meant for the assistant. Runs on text already transcribed on the Mac,
/// so nothing is sent to a model until the wake phrase is heard.
public struct WakeWordMatcher: Sendable {
    public enum Result: Equatable, Sendable {
        /// Not addressed to the assistant.
        case ignored
        /// The wake phrase alone: the assistant should listen for the request.
        case wake
        /// The wake phrase followed by a request.
        case command(String)
    }

    public var phrases: [String]

    public init(phrases: [String]) { self.phrases = phrases }

    public static let defaultPhrases = ["hey mac", "ei mac", "oi mac", "ok mac", "assistente", "mac assistant"]

    public func match(_ transcript: String) -> Result {
        // Tokens keep the user's own spelling; their normalized form is what gets compared.
        let tokens = transcript.split(whereSeparator: \.isWhitespace).map(String.init)
        let folded = tokens.map { Self.normalize($0) }
        let spoken = folded.enumerated().filter { !$0.element.isEmpty }
        guard !spoken.isEmpty else { return .ignored }
        let words = spoken.map { $0.element.split(separator: " ").map(String.init) }.flatMap { $0 }
        // A token like "mac," normalizes to one word, but "mac-assistant" to two; compare on words.
        for phrase in phrases.map({ Self.normalize($0).split(separator: " ").map(String.init) }).filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
            guard words.count >= phrase.count, Array(words.prefix(phrase.count)) == phrase else { continue }
            // Drop whole tokens until the phrase's words are used up.
            var remaining = phrase.count
            var index = 0
            while remaining > 0, index < tokens.count {
                remaining -= folded[index].split(separator: " ").count
                index += 1
            }
            guard remaining == 0 else { continue }
            var tail = tokens[index...].joined(separator: " ")
            while let first = tail.first, ",.:;! ".contains(first) { tail.removeFirst() }
            return Self.normalize(tail).isEmpty ? .wake : .command(tail)
        }
        return .ignored
    }

    /// Lower case, no accents, no punctuation, single spaces.
    static func normalize(_ text: String) -> String {
        String(text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .map { $0.isLetter || $0.isNumber ? $0 : " " })
            .split(separator: " ").joined(separator: " ")
    }

    /// Words that cancel the assistant mid-sentence while it talks.
    public static func isStop(_ transcript: String) -> Bool {
        ["para", "pare", "stop", "cancela", "cancelar", "cala a boca", "silencio", "chega"].contains(normalize(transcript))
    }
}
