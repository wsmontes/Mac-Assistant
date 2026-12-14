import Foundation

/// Cuts a stream of loudness readings into utterances. Cheap enough to run all day: nothing is transcribed
/// and no tokens are spent while the room is quiet.
public struct SpeechGate: Sendable {
    public enum Event: Equatable, Sendable {
        case speechStarted
        /// Speech ended after a pause. `duration` is the length of the utterance in seconds, without trailing silence.
        case speechEnded(duration: Double)
        /// Sound too short to be speech (a click, a cough).
        case discarded
    }

    public var threshold: Float
    public var minimumSpeech: Double
    public var endSilence: Double
    public var maximumSpeech: Double

    private var speaking = false
    private var speechTime = 0.0
    private var silenceTime = 0.0

    public init(threshold: Float = 0.015, minimumSpeech: Double = 0.25, endSilence: Double = 0.8, maximumSpeech: Double = 30) {
        self.threshold = threshold
        self.minimumSpeech = minimumSpeech
        self.endSilence = endSilence
        self.maximumSpeech = maximumSpeech
    }

    public var isSpeaking: Bool { speaking }

    /// Feed one loudness reading (RMS, 0…1) covering `seconds` of audio.
    public mutating func feed(level: Float, seconds: Double) -> Event? {
        // Once speech has begun, a softer sound still counts as speech, so the dip between two words or a quiet "c" does not cut it short.
        let loud = level >= (speaking ? threshold * 0.55 : threshold)
        if !speaking {
            guard loud else { return nil }
            speaking = true
            speechTime = seconds
            silenceTime = 0
            return .speechStarted
        }
        if loud {
            speechTime += silenceTime + seconds
            silenceTime = 0
        } else {
            silenceTime += seconds
        }
        if silenceTime >= endSilence || speechTime >= maximumSpeech {
            let duration = speechTime
            reset()
            return duration >= minimumSpeech ? .speechEnded(duration: duration) : .discarded
        }
        return nil
    }

    public mutating func reset() {
        speaking = false
        speechTime = 0
        silenceTime = 0
    }
}
