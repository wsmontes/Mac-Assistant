import Foundation
import Observation

/// A WhatsApp export being imported, transcribed and turned into a timeline.
@MainActor @Observable
public final class ConversationJob: Identifiable {
    public enum State: Equatable {
        case queued, loading
        case transcribing(done: Int, total: Int)
        case ready
        case failed(String)
    }

    public nonisolated let id = UUID()
    public let sourceURL: URL
    public internal(set) var state: State = .queued
    public internal(set) var chat: WhatsAppChat?
    public internal(set) var transcripts: [String: [Segment]] = [:]
    public internal(set) var failures: [String: String] = [:]
    public internal(set) var descriptions: [String: String] = [:]
    public internal(set) var engineName = ""
    var temporaryFolder: URL?

    public var title: String { chat?.title ?? sourceURL.deletingPathExtension().lastPathComponent }
    public var timeline: Timeline? {
        chat.map { Timeline(chat: $0, transcripts: transcripts, failures: failures, descriptions: descriptions) }
    }

    init(sourceURL: URL) { self.sourceURL = sourceURL }

    func cleanUp() {
        if let temporaryFolder { try? FileManager.default.removeItem(at: temporaryFolder) }
        temporaryFolder = nil
    }
}

/// Imports WhatsApp exports one at a time.
@MainActor @Observable
public final class ConversationLibrary {
    public private(set) var conversations: [ConversationJob] = []
    public private(set) var current: ConversationJob?

    public var settingsProvider: () -> TranscriptionSettings
    public var engineFactory: (TranscriptionSettings) -> TranscriptionEngine
    public var onJobFinished: ((ConversationJob) -> Void)?

    public init(
        settingsProvider: @escaping () -> TranscriptionSettings,
        engineFactory: @escaping (TranscriptionSettings) -> TranscriptionEngine = Engines.make
    ) {
        self.settingsProvider = settingsProvider
        self.engineFactory = engineFactory
    }

    @discardableResult
    public func add(_ url: URL) -> ConversationJob {
        let job = ConversationJob(sourceURL: url)
        conversations.insert(job, at: 0)
        pump()
        return job
    }

    public func remove(_ job: ConversationJob) {
        guard job !== current else { return }
        job.cleanUp()
        conversations.removeAll { $0.id == job.id }
    }

    private func pump() {
        guard current == nil, let job = conversations.last(where: { $0.state == .queued }) else { return }
        current = job
        Task {
            await run(job)
            current = nil
            onJobFinished?(job)
            pump()
        }
    }

    private func run(_ job: ConversationJob) async {
        job.state = .loading
        let url = job.sourceURL
        let loaded = await Task.detached { () -> Result<(WhatsAppExport, WhatsAppChat), Error> in
            Result { let export = try WhatsAppExport.open(url); return (export, try export.load()) }
        }.value

        let chat: WhatsAppChat
        switch loaded {
        case .failure(let error):
            job.state = .failed(error.localizedDescription)
            return
        case .success(let (export, parsed)):
            job.temporaryFolder = export.temporaryFolder
            job.chat = parsed
            chat = parsed
        }

        let settings = settingsProvider()
        let engine = engineFactory(settings)
        job.engineName = engine.displayName

        var seen = Set<String>()
        let targets = chat.attachmentsToTranscribe.filter { seen.insert($0.fileName ?? "").inserted }
        for (index, attachment) in targets.enumerated() {
            job.state = .transcribing(done: index, total: targets.count)
            guard let name = attachment.fileName, let fileURL = attachment.fileURL else { continue }
            do {
                job.transcripts[name] = try await engine.transcribe(fileURL: fileURL, language: settings.languageCode)
            } catch {
                job.failures[name] = error.localizedDescription
            }
        }
        job.state = .ready
    }
}
