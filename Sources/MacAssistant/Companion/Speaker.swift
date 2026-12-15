import AVFoundation
import NaturalLanguage

/// Reads text aloud with the system voice that matches the language of the text.
@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private(set) var isSpeaking = false
    var onFinished: (() -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        let clean = Self.plain(text)
        guard !clean.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: clean)
        if let language = NLLanguageRecognizer.dominantLanguage(for: clean)?.rawValue {
            let preferred = language == "pt" ? "pt-BR" : (language == "en" ? "en-US" : language)
            utterance.voice = AVSpeechSynthesisVoice(language: preferred) ?? AVSpeechSynthesisVoice(language: language)
        }
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { finished() }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { finished() }

    private nonisolated func finished() {
        Task { @MainActor in
            isSpeaking = synthesizer.isSpeaking
            if !isSpeaking { onFinished?() }
        }
    }

    /// Markdown and code do not read well aloud.
    static func plain(_ text: String) -> String {
        var t = text.replacingOccurrences(of: "```[\\s\\S]*?```", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "[*_`#>]", with: "", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
