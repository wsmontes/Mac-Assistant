import Foundation
import Observation

@MainActor @Observable
public final class TranscriptionJob: Identifiable {
    public enum State: Equatable {
        case queued, running, finished
        case failed(String)
    }

    public nonisolated let id: UUID
    public let fileURL: URL
    public let createdAt: Date
    public internal(set) var state: State = .queued
    public internal(set) var segments: [Segment] = []
    public internal(set) var engineName = ""
    public internal(set) var elapsed: TimeInterval?

    public var title: String { fileURL.deletingPathExtension().lastPathComponent }
    public var fullText: String { segments.map(\.text).joined(separator: "\n") }

    init(fileURL: URL) {
        id = UUID()
        createdAt = Date()
        self.fileURL = fileURL
    }

    init(_ saved: SavedTranscript) {
        id = saved.id
        createdAt = saved.created
        fileURL = saved.file
        segments = saved.segments
        engineName = saved.engine
        elapsed = saved.elapsed
        state = .finished
    }

    /// The finished transcript as it can be kept, or nil while there is none.
    public var saved: SavedTranscript? {
        guard state == .finished else { return nil }
        return SavedTranscript(id: id, file: fileURL, created: createdAt, engine: engineName, elapsed: elapsed, segments: segments)
    }
}

/// Runs transcription jobs one at a time, in the order they were added.
@MainActor @Observable
public final class JobQueue {
    /// Newest first, which is the order the UI shows.
    public private(set) var jobs: [TranscriptionJob] = []
    public private(set) var current: TranscriptionJob?

    public var settingsProvider: () -> TranscriptionSettings
    public var engineFactory: (TranscriptionSettings) -> TranscriptionEngine
    public var onJobFinished: ((TranscriptionJob) -> Void)?
    public var onJobRemoved: ((TranscriptionJob) -> Void)?

    public var isRunning: Bool { current != nil }
    public var queuedCount: Int { jobs.filter { $0.state == .queued }.count }

    public init(
        settingsProvider: @escaping () -> TranscriptionSettings,
        engineFactory: @escaping (TranscriptionSettings) -> TranscriptionEngine = Engines.make
    ) {
        self.settingsProvider = settingsProvider
        self.engineFactory = engineFactory
    }

    /// Shows transcripts from earlier runs of the app. Newest first.
    public func restore(_ saved: [SavedTranscript]) {
        let known = Set(jobs.map(\.id))
        jobs += saved.filter { !known.contains($0.id) }.map(TranscriptionJob.init)
    }

    @discardableResult
    public func add(_ urls: [URL]) -> [TranscriptionJob] {
        var created: [TranscriptionJob] = []
        for url in urls where url.isFileURL {
            let job = TranscriptionJob(fileURL: url)
            jobs.insert(job, at: 0)
            created.append(job)
        }
        pump()
        return created
    }

    public func remove(_ job: TranscriptionJob) {
        guard job.state != .running else { return }
        jobs.removeAll { $0.id == job.id }
        onJobRemoved?(job)
    }

    public func clearFinished() {
        let finished = jobs.filter { $0.state != .queued && $0.state != .running }
        jobs.removeAll { $0.state != .queued && $0.state != .running }
        finished.forEach { onJobRemoved?($0) }
    }

    private func pump() {
        guard current == nil, let job = jobs.last(where: { $0.state == .queued }) else { return }
        current = job
        job.state = .running
        let settings = settingsProvider()
        let engine = engineFactory(settings)
        job.engineName = engine.displayName
        let start = Date()
        Task {
            do {
                job.segments = try await engine.transcribe(fileURL: job.fileURL, language: settings.languageCode)
                job.state = .finished
            } catch {
                job.state = .failed(error.localizedDescription)
            }
            job.elapsed = Date().timeIntervalSince(start)
            current = nil
            onJobFinished?(job)
            pump()
        }
    }
}
