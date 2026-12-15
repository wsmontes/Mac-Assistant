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
        let fuzzy = fuzzyMatch(tokens: tokens, folded: folded)
        if fuzzy != .ignored { return fuzzy }
        // A short call often loses its last word to the recognizer: "Oi Mac" comes back as just "Oi".
        if words.count == 1, ["oi", "ei", "hey"].contains(words[0]) { return .wake }
        return .ignored
    }

    /// Words a speech recognizer commonly produces for a short name, even when the user said it correctly.
    static let soundAlikes: [String: Set<String>] = ["mac": ["mack", "mak", "mec", "max", "mag", "mach", "mark", "neck"]]
    private static let notGreetings: Set<String> = ["the", "a", "an", "my", "your", "this", "that", "his", "her", "o", "a", "um", "uma", "meu", "seu", "no", "do", "de"]

    /// Second chance for "greeting + name" phrases: recognizers often hear "hey mac" as "game mac" or "oi neck".
    private func fuzzyMatch(tokens: [String], folded: [String]) -> Result {
        guard tokens.count >= 2, folded.count == tokens.count else { return .ignored }
        for phrase in phrases.map({ Self.normalize($0).split(separator: " ").map(String.init) }) where phrase.count == 2 {
            let greeting = phrase[0], name = phrase[1]
            let first = folded[0], second = folded[1]
            guard !second.contains(" "), !first.contains(" ") else { continue }
            let nameClose = Self.distance(second, name) <= 1 && name.count >= 3
            let nameAlias = Self.soundAlikes[name]?.contains(second) == true
            let greetingClose = Self.distance(first, greeting) <= 1
            let shortLead = first.count <= 4 && !Self.notGreetings.contains(first)
            guard (greetingClose && (nameClose || nameAlias)) || (nameClose && shortLead) else { continue }
            var tail = tokens[2...].joined(separator: " ")
            while let c = tail.first, ",.:;! ".contains(c) { tail.removeFirst() }
            return Self.normalize(tail).isEmpty ? .wake : .command(tail)
        }
        return .ignored
    }

    /// Edit distance between two short words.
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var row = [i]
            for j in 1...b.count {
                row.append(min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)))
            }
            previous = row
        }
        return previous[b.count]
    }

    /// Lower case, no accents, no punctuation, single spaces.
    public static func normalize(_ text: String) -> String {
        String(text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .map { $0.isLetter || $0.isNumber ? $0 : " " })
            .split(separator: " ").joined(separator: " ")
    }

    /// Ends a voice session: "that's all", "thanks, bye".
    public static func isGoodbye(_ transcript: String) -> Bool {
        let words = normalize(transcript)
        let exact: Set<String> = ["tchau", "ate logo", "e so isso", "so isso", "era so isso", "pode parar de ouvir", "encerrar", "fim", "bye", "goodbye", "thats all", "that s all", "that is all", "see you"]
        if exact.contains(words) { return true }
        // "valeu, tchau" / "obrigado, é só isso"
        return words.split(separator: " ").count <= 10 && (words.hasSuffix(" tchau") || words.hasSuffix(" e so isso") || words.hasSuffix(" bye") || words.hasSuffix(" ate logo"))
    }

    /// Words that cancel everything running, not just the sentence being spoken.
    public static func isStopAll(_ transcript: String) -> Bool {
        ["para tudo", "pare tudo", "cancela tudo", "cancelar tudo", "cancela todas", "para todas", "stop everything", "cancel everything", "stop all", "cancel all"].contains(normalize(transcript))
    }

    /// Words that cancel the assistant mid-sentence while it talks.
    public static func isStop(_ transcript: String) -> Bool {
        ["para", "pare", "stop", "cancela", "cancelar", "cala a boca", "silencio", "chega"].contains(normalize(transcript))
    }

    /// Candidate recognition languages, Portuguese and English first when present in the user's preferences,
    /// followed by a safe fallback so short bilingual commands are still understood.
    public static func preferredLanguages(_ identifiers: [String], maxCount: Int = 3) -> [String] {
        var codes: [String] = []
        for identifier in identifiers {
            let code = Locale(identifier: identifier).language.languageCode?.identifier ?? identifier
            if !code.isEmpty, !codes.contains(code) { codes.append(code) }
        }
        for fallback in ["pt", "en"] where !codes.contains(fallback) && codes.count < maxCount {
            codes.append(fallback)
        }
        return Array(codes.prefix(max(1, maxCount)))
    }
}
