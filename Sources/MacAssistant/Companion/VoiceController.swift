import AVFoundation
import CoreAudio
import NaturalLanguage
import AppKit
import AssistantCore

/// Always-on listening that costs nothing until the wake phrase is heard:
/// microphone level → speech gate → on-device transcription → wake phrase → assistant.
@MainActor @Observable
final class VoiceController {
    enum State: Equatable { case off, needsPermission, listening, hearing, transcribing, speaking }

    private(set) var state: State = .off
    private(set) var lastHeard = ""
    /// Why the last utterance could not be used (transcription failed), shown in Settings instead of failing silently.
    private(set) var issue: String?
    private var lastLanguage: String?
    /// Smoothed microphone loudness, 0…1, for the presence orb.
    private(set) var level: Float = 0
    /// Until this moment, speech is treated as addressed to the assistant without the wake phrase.
    private(set) var conversationUntil = Date.distantPast
    /// True from "Oi Mac" until the session times out or the user says goodbye. While open, no wake phrase is needed.
    var isSessionOpen: Bool { isListening && Date() < conversationUntil }
    /// The line shown as a subtitle: what was just heard, or what the assistant is saying.
    private(set) var caption: (text: String, isAssistant: Bool)?
    private var captionToken = 0
    /// What the assistant said lately, to recognise its own voice coming back through the microphone.
    private var recentlySaid: [(words: Set<String>, at: Date)] = []
    private var utteranceOverlappedSpeech = false
    /// Set by goodbye; cleared when the user calls the assistant again.
    private var sessionClosed = false

    private let engine = AVAudioEngine()
    private let speaker = Speaker()
    private var configObserver: NSObjectProtocol?
    private let config: ConfigStore
    private let agent: AgentSession
    private let transcriber = LocalTranscriber()
    private var gate = SpeechGate()
    private var captured: [Float] = []
    private var preRoll: [[Float]] = []
    private var sampleRate = 16_000.0
    private var transcriptionTask: Task<Void, Never>?
    private var transcriptionGeneration = 0
    /// Utterances that finished while the previous one was still being transcribed. Their audio is kept in order.
    private var queuedUtterances: [(samples: [Float], rate: Double, whileSpeaking: Bool)] = []
    /// Spoken delegations run here, side by side, so the assistant is never tied up with one thing.
    var tasks: TaskCenter?
    /// Lines waiting for a gap: the assistant does not talk over the user.
    private var spokenQueue: [String] = []

    /// Writes what the voice pipeline heard and decided, only when `defaults write com.wsmontes.mac-assistant voiceDebug -bool true`.
    private static func debug(_ line: String) {
        guard UserDefaults.standard.bool(forKey: "voiceDebug") else { return }
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/voice-debug.log")
        let entry = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(entry.utf8)); try? handle.close()
        } else {
            try? entry.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    init(agent: AgentSession, config: ConfigStore) {
        self.agent = agent
        self.config = config
        speaker.onFinished = { [weak self] in
            guard let self else { return }
            // After goodbye the closing words must not reopen the session.
            if !self.sessionClosed { self.extendConversation() }
            if self.state == .speaking { self.state = .listening }
            self.pump()
        }
    }

    var isListening: Bool { state != .off && state != .needsPermission }

    func start() {
        guard state == .off || state == .needsPermission else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in granted ? self.begin() : (self.state = .needsPermission) }
            }
        default: state = .needsPermission
        }
    }

    func stop() {
        guard isListening || state == .needsPermission else { return }
        if let observer = configObserver { NotificationCenter.default.removeObserver(observer); configObserver = nil }
        transcriptionGeneration += 1
        transcriptionTask?.cancel()
        transcriptionTask = nil
        queuedUtterances.removeAll()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        speaker.stop()
        captured = []
        preRoll = []
        gate.reset()
        state = .off
    }

    private func begin() {
        let input = engine.inputNode
        // macOS may route the default input to Bluetooth headphones whose microphone delivers silence
        // (AirPods with A2DP active). Keep the built-in microphone for listening while they stay the output.
        if let device = Self.builtInFallbackInput(), let unit = input.audioUnit {
            var id = device
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioObjectID>.size))
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { state = .needsPermission; return }
        sampleRate = format.sampleRate
        applySensitivity()
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let channel = buffer.floatChannelData?[0] else { return }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))).squareRoot()
            Task { @MainActor in self?.consume(samples, level: rms) }
        }
        do {
            try engine.start()
            state = .listening
        } catch {
            input.removeTap(onBus: 0)
            state = .needsPermission
            return
        }
        if configObserver == nil {
            configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.restartEngineIfListening() }
            }
        }
    }

    /// Restarts the capture so it follows a changed default input (headphones connected, device unplugged).
    private func restartEngineIfListening() {
        guard state == .listening || state == .hearing else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        captured = []
        preRoll = []
        gate.reset()
        begin()
    }

    /// Returns a built-in microphone when the system default input is a Bluetooth device that does not
    /// capture audio on this Mac; nil means keep the system default.
    private static func builtInFallbackInput() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var current = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &current) == noErr, current != 0 else { return nil }
        guard transportType(current) == kAudioDeviceTransportTypeBluetooth || transportType(current) == kAudioDeviceTransportTypeBluetoothLE else { return nil }
        var devicesAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var devicesSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, 0, nil, &devicesSize) == noErr else { return nil }
        let count = Int(devicesSize) / MemoryLayout<AudioObjectID>.size
        var devices = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, 0, nil, &devicesSize, &devices) == noErr else { return nil }
        return devices.first { $0 != current && transportType($0) == kAudioDeviceTransportTypeBuiltIn && hasInputStreams($0) }
    }

    private static func transportType(_ device: AudioObjectID) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func hasInputStreams(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { memory.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, memory) == noErr else { return false }
        return memory.bindMemory(to: AudioBufferList.self, capacity: 1).pointee.mNumberBuffers > 0
    }

    /// How far above the room's own noise a sound must be to count as speech.
    private var noiseMultiplier: Float { switch config.string("voice.sensitivity") { case "low": 6; case "high": 2.5; default: 4 } }
    private var noiseFloor: Float = 0.004

    private func applySensitivity() {
        gate.threshold = min(max(noiseFloor * noiseMultiplier, 0.006), 0.03)
    }

    private func consume(_ samples: [Float], level: Float) {
        // While the assistant talks, the microphone would hear it, so only a stop command is listened for.
        // While a previous utterance is being transcribed, new speech is still gated and queued, never dropped.
        guard state == .listening || state == .hearing || state == .speaking || state == .transcribing else { return }
        self.level = self.level * 0.6 + min(level * 12, 1) * 0.4
        let seconds = Double(samples.count) / sampleRate
        // Learn how loud this room is when nobody is talking, so a quiet voice in a quiet room is still heard.
        if !gate.isSpeaking, level < gate.threshold { noiseFloor = noiseFloor * 0.98 + level * 0.02; applySensitivity() }
        if !gate.isSpeaking {
            preRoll.append(samples)
            if preRoll.count > 8 { preRoll.removeFirst() }
        }
        switch gate.feed(level: level, seconds: seconds) {
        case .speechStarted:
            Self.debug("gate: speech started level=\(String(format: "%.3f", level)) threshold=\(gate.threshold) state=\(state)")
            captured = preRoll.flatMap { $0 }
            preRoll = []
            utteranceOverlappedSpeech = speaker.isSpeaking
            if state == .listening { state = .hearing }
        case .speechEnded:
            captured += samples
            finishUtterance()
        case .discarded:
            Self.debug("gate: discarded as too short")
            captured = []
            if state == .hearing { state = .listening; pump() }
        case nil:
            if gate.isSpeaking { captured += samples }
        }
    }

    private func finishUtterance() {
        let samples = captured
        captured = []
        Self.debug("utterance \(String(format: "%.1f", Double(samples.count) / sampleRate))s languages=\(Locale.preferredLanguages)")
        let wasSpeaking = speaker.isSpeaking || utteranceOverlappedSpeech
        utteranceOverlappedSpeech = false
        let rate = sampleRate
        if state == .transcribing {
            // Preserve the audio and transcribe it next, instead of discarding speech that arrived during processing.
            queuedUtterances.append((samples, rate, wasSpeaking))
            Self.debug("queued utterance while transcribing, pending=\(queuedUtterances.count)")
            return
        }
        startTranscription(samples: samples, rate: rate, wasSpeaking: wasSpeaking)
    }

    private func startTranscription(samples: [Float], rate: Double, wasSpeaking: Bool) {
        state = .transcribing
        let configured = config.string("voice.language")
        let inConversation = Date() < conversationUntil
        let matcher = WakeWordMatcher(phrases: config.strings("voice.wakePhrases"))
        let hints = matcher.phrases.map { $0.capitalized }
        // Apple's engine has no language detection, so "auto" tries the user's own languages (Portuguese and
        // English included), with the last one that worked first.
        var languages: [String?] = configured == "auto" ? [] : [configured]
        if configured == "auto" {
            var codes = WakeWordMatcher.preferredLanguages(Locale.preferredLanguages, maxCount: 3)
            if let last = lastLanguage, let index = codes.firstIndex(of: last) { codes.remove(at: index); codes.insert(last, at: 0) }
            languages = codes.prefix(3).map { Optional($0) }
        }
        transcriptionGeneration += 1
        let generation = transcriptionGeneration
        transcriptionTask?.cancel()
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            var best = ""
            var bestLanguage: String?
            var bestLooksRight = false
            var failure: String?
            for language in languages {
                if Task.isCancelled || generation != self.transcriptionGeneration || self.state == .off { return }
                do {
                    let text = try await self.transcriber.transcribe(samples: samples, sampleRate: rate, language: language, hints: hints).trimmingCharacters(in: .whitespacesAndNewlines)
                    if Task.isCancelled || generation != self.transcriptionGeneration || self.state == .off { return }
                    Self.debug("lang=\(language ?? "nil") heard=\"\(text)\" match=\(matcher.match(text))")
                    // Without a wake phrase to go on, keep the reading whose text really is in the language it was decoded as.
                    let spokenAs = language.flatMap { NLLanguage(rawValue: $0) }
                    let looksRight = spokenAs == nil || NLLanguageRecognizer.dominantLanguage(for: text) == spokenAs
                    if !text.isEmpty, best.isEmpty || (looksRight && !bestLooksRight) { best = text; bestLanguage = language; bestLooksRight = looksRight }
                    if matcher.match(text) != .ignored || WakeWordMatcher.isStop(text) { best = text; bestLanguage = language; break }
                    if inConversation, !text.isEmpty { break }
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled || generation != self.transcriptionGeneration || self.state == .off { return }
                    Self.debug("lang=\(language ?? "nil") ERROR \(error.localizedDescription.prefix(200))")
                    failure = error.localizedDescription.split(separator: "\n").first.map(String.init) ?? String(localized: "Transcription failed.")
                }
            }
            guard !Task.isCancelled, generation == self.transcriptionGeneration, self.state != .off else { return }
            if best.isEmpty, let failure { self.issue = failure } else if !best.isEmpty { self.issue = nil; self.lastLanguage = bestLanguage }
            self.handle(best, whileSpeaking: wasSpeaking)
        }
    }

    private func nextQueuedUtterance() -> (samples: [Float], rate: Double, whileSpeaking: Bool)? {
        guard state != .off, !queuedUtterances.isEmpty else { return nil }
        return queuedUtterances.removeFirst()
    }

    private func handle(_ text: String, whileSpeaking: Bool) {
        defer {
            if state != .off {
                if let next = nextQueuedUtterance() {
                    startTranscription(samples: next.samples, rate: next.rate, wasSpeaking: next.whileSpeaking)
                } else if state == .transcribing {
                    state = speaker.isSpeaking ? .speaking : .listening
                    pump()
                }
            }
        }
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return }
        if isOwnVoice(spoken) { Self.debug("ignored own voice: \"\(spoken)\""); return }
        lastHeard = spoken
        let inConversation = Date() < conversationUntil
        Self.debug("handle \"\(spoken)\" whileSpeaking=\(whileSpeaking) busy=\(agent.isBusy) tasks=\(tasks?.running.count ?? 0) inConversation=\(inConversation)")
        let working = agent.isBusy || tasks?.hasActive == true
        if WakeWordMatcher.isStop(spoken), whileSpeaking || working {
            silence()
            if agent.isBusy { agent.cancel() }
            tasks?.handle(spoken)
            return
        }
        if inConversation, WakeWordMatcher.isGoodbye(spoken) {
            silence()
            closeSession()
            sessionClosed = true
            announce(NLLanguageRecognizer.dominantLanguage(for: spoken)?.rawValue == "en" ? "Talk to you later." : "Até logo.")
            return
        }
        let matcher = WakeWordMatcher(phrases: config.strings("voice.wakePhrases"))
        switch matcher.match(spoken) {
        case .command(let command):
            sessionClosed = false
            // Talking over the assistant is an interruption: it stops mid-sentence and listens.
            if whileSpeaking { silence() }
            dispatch(command)
        case .wake:
            sessionClosed = false
            if whileSpeaking { silence() }
            extendConversation()
            NSSound(named: "Tink")?.play()
        case .ignored:
            if whileSpeaking { return }
            // Inside an open session everything is for the assistant, but a stray word or two is noise, not a request.
            if inConversation, spoken.split(whereSeparator: \.isWhitespace).count >= 2 { dispatch(spoken) }
        }
    }

    /// Developer aid behind `macassistant://hear`: treat a sentence as if it had been spoken to the assistant.
    func simulate(_ text: String) { dispatch(text) }

    /// True when most of the words were just spoken by the assistant itself.
    private func isOwnVoice(_ text: String) -> Bool {
        let heard = Set(WakeWordMatcher.normalize(text).split(separator: " ").map(String.init))
        guard heard.count >= 2 else { return false }
        return recentlySaid.contains { line in
            Date().timeIntervalSince(line.at) < 20 && Double(heard.intersection(line.words).count) / Double(heard.count) >= 0.75
        }
    }

    /// Closes the session without cutting off what the assistant is saying, so a farewell can finish.
    func endSession() {
        Self.debug("session closed")
        closeSession()
        sessionClosed = true
    }

    private func dispatch(_ text: String) {
        extendConversation()
        Self.debug("dispatch \"\(text)\"")
        showCaption(text, assistant: false, seconds: 5)
        tasks?.handle(text)
    }

    // MARK: Speaking

    /// Says something about a task. It waits while the user is talking, and a long queue drops its oldest lines.
    func announce(_ text: String) {
        Self.debug("announce \"\(text)\"")
        // Muted: the words still appear as a subtitle, but nothing is read aloud.
        guard config.bool("voice.speakReplies") else {
            showCaption(text, assistant: true, seconds: 8)
            if isSessionOpen, !sessionClosed { extendConversation() }
            return
        }
        guard isListening else { return }
        spokenQueue.append(text)
        if spokenQueue.count > 6 { spokenQueue.removeFirst() }
        pump()
    }

    /// Stops talking and forgets what was waiting to be said.
    func silence() {
        spokenQueue.removeAll()
        speaker.stop()
        if state == .speaking { state = .listening }
    }

    func pump() {
        guard state == .listening, !speaker.isSpeaking, !spokenQueue.isEmpty else { return }
        state = .speaking
        let line = spokenQueue.removeFirst()
        recentlySaid.append((Set(WakeWordMatcher.normalize(line).split(separator: " ").map(String.init)), Date()))
        recentlySaid.removeAll { Date().timeIntervalSince($0.at) > 30 }
        showCaption(line, assistant: true, seconds: 10)
        speaker.speak(line)
    }

    private func showCaption(_ text: String, assistant: Bool, seconds: Double) {
        captionToken += 1
        let token = captionToken
        caption = (text, assistant)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if self?.captionToken == token { self?.caption = nil }
        }
    }

    /// Keeps the session open while tasks are working, so the user can come back to them without the wake phrase.
    func keepSessionOpen(whileWorking working: Bool) {
        if working, isSessionOpen, !sessionClosed { extendConversation() }
    }

    private func closeSession() {
        conversationUntil = .distantPast
        caption = nil
    }

    private func extendConversation() {
        conversationUntil = Date().addingTimeInterval(Double(max(config.int("voice.followUpSeconds"), 0)))
    }

    /// Says something unprompted (a routine result, or the `speak` tool).
    func say(_ text: String) {
        guard !QuietHours.contains(Date(), spec: config.string("initiative.quietHours")) else { return }
        if isListening { announce(text) } else { speaker.speak(text) }
    }

    /// Re-reads settings the assistant may have changed.
    func syncWithConfig() {
        if config.bool("voice.enabled") { if state == .off { start() } } else if isListening { stop() }
        applySensitivity()
        pump()
    }
}

/// Transcribes short utterances on this Mac only, so always-on listening never uploads audio.
actor LocalTranscriber {
    func transcribe(samples: [Float], sampleRate: Double, language: String?, hints: [String] = []) async throws -> String {
        try Task.checkCancellation()
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return "" }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utterance-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        if UserDefaults.standard.bool(forKey: "voiceDebug") { Self.keepForDebugging(url) }
        try Task.checkCancellation()
        return try await transcribe(file: url, language: language, hints: hints)
    }

    func transcribe(file url: URL, language: String?, hints: [String] = []) async throws -> String {
        try Task.checkCancellation()
        var settings = await MainActor.run { TranscriptionSettings.fromDefaults() }
        if settings.engine == .api { settings.engine = EngineID.apple.isAvailable ? .apple : .whisper }
        if let language { settings.language = language == "auto" && settings.engine == .apple ? "pt-BR" : language }
        let segments: [Segment]
        if settings.engine == .apple {
            segments = try await AppleSpeechTranscriber().transcribe(fileURL: url, language: settings.languageCode, contextualStrings: hints)
        } else {
            segments = try await Engines.make(settings).transcribe(fileURL: url, language: settings.languageCode)
        }
        try Task.checkCancellation()
        return segments.map(\.text).joined(separator: " ")
    }

    /// With voice debugging on, keeps the last recordings so a misheard phrase can be replayed and studied.
    private static func keepForDebugging(_ url: URL) {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/voice-debug")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        try? FileManager.default.copyItem(at: url, to: folder.appendingPathComponent("utterance-\(stamp).wav"))
        let old = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        for file in old.dropLast(30) { try? FileManager.default.removeItem(at: file) }
    }
}
