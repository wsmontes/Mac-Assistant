import Foundation

/// Something a monitor noticed. The same problem keeps its id, so it is reported once and goes away when it is solved.
public struct Finding: Codable, Equatable, Identifiable, Sendable {
    public enum Severity: String, Codable, Sendable { case note, warning, problem }
    public var id: String
    public var severity: Severity
    public var title: String
    public var detail: String
    /// What to ask the assistant so it repairs this, when it can.
    public var repair: String?
    public var since: Date

    public init(_ id: String, _ severity: Severity, title: String, detail: String = "", repair: String? = nil, since: Date = Date()) {
        self.id = id; self.severity = severity; self.title = title; self.detail = detail; self.repair = repair; self.since = since
    }
}

public struct MonitorReport: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var ran: Date
    public var seconds: Double
    /// One line on what it found in order, or why it could not look.
    public var line: String
    public var findings: [Finding]
    public var failed: Bool
}

/// A small independent check with its own pace.
public struct Monitor: Sendable {
    public struct Result: Sendable {
        public var line: String
        public var findings: [Finding]
        public init(_ line: String, _ findings: [Finding] = []) { self.line = line; self.findings = findings }
    }
    public var id: String
    public var name: String
    public var every: TimeInterval
    public var timeout: TimeInterval
    public var look: @Sendable () async throws -> Result
    public init(id: String, name: String, every: TimeInterval, timeout: TimeInterval = 60, look: @escaping @Sendable () async throws -> Result) {
        self.id = id; self.name = name; self.every = every; self.timeout = timeout; self.look = look
    }
}

/// Runs the monitors side by side. One that fails, or never returns, is marked and does not hold up the others or the assistant.
public actor MonitorBoard {
    private var monitors: [Monitor] = []
    private var reports: [String: MonitorReport] = [:]
    private var working: Set<String> = []
    private let file: URL?
    private let changed: @Sendable ([MonitorReport], [Finding]) -> Void

    public static var defaultFile: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Monitors.json") }

    /// `changed` gets every report and only the findings that are new.
    public init(file: URL? = MonitorBoard.defaultFile, changed: @escaping @Sendable ([MonitorReport], [Finding]) -> Void = { _, _ in }) {
        self.file = file
        self.changed = changed
        if let file { for report in Self.load(file) { reports[report.id] = report } }
    }

    public static func load(_ file: URL = MonitorBoard.defaultFile) -> [MonitorReport] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([MonitorReport].self, from: $0) } ?? []
    }

    public func register(_ monitor: Monitor) { monitors.removeAll { $0.id == monitor.id }; monitors.append(monitor) }

    public func all() -> [MonitorReport] { monitors.compactMap { reports[$0.id] } }

    /// Starts every monitor that is due and returns at once.
    public func tick(now: Date = Date()) {
        for monitor in monitors where !working.contains(monitor.id) && reports[monitor.id].map({ now.timeIntervalSince($0.ran) >= monitor.every }) ?? true { begin(monitor) }
    }

    /// Runs them all, now, and waits.
    public func runAll() async {
        await withTaskGroup(of: Void.self) { group in
            for monitor in monitors where !working.contains(monitor.id) { working.insert(monitor.id); group.addTask { await self.run(monitor) } }
        }
    }

    private func begin(_ monitor: Monitor) {
        working.insert(monitor.id)
        Task.detached(priority: .utility) { await self.run(monitor) }
    }

    private func run(_ monitor: Monitor) async {
        let started = Date()
        let result = await Self.limited(monitor.timeout) { try await monitor.look() }
        var report = MonitorReport(id: monitor.id, name: monitor.name, ran: started, seconds: Date().timeIntervalSince(started), line: "", findings: [], failed: false)
        let before = reports[monitor.id]?.findings ?? []
        switch result {
        case .success(let found):
            report.line = found.line
            report.findings = found.findings.map { finding in
                var finding = finding
                if let old = before.first(where: { $0.id == finding.id }) { finding.since = old.since }
                return finding
            }
        case .failure(let error):
            report.failed = true
            report.line = error.localizedDescription
            // Not being able to look is not the same as the problem being gone.
            report.findings = before
        }
        working.remove(monitor.id)
        reports[monitor.id] = report
        let known = Set(before.map(\.id))
        let all = all()
        if let file, let data = try? JSONEncoder().encode(all) { try? data.write(to: file, options: .atomic) }
        changed(all, report.findings.filter { !known.contains($0.id) })
    }

    struct TooSlow: LocalizedError { var errorDescription: String? { "The check took too long." } }

    /// Gives up waiting after `seconds`, even when the work ignores being cancelled.
    static func limited<T: Sendable>(_ seconds: TimeInterval, _ body: @escaping @Sendable () async throws -> T) async -> Swift.Result<T, Error> {
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            let work = Task { do { once.finish(.success(try await body())) } catch { once.finish(.failure(error)) } }
            Task { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); once.finish(.failure(TooSlow())); work.cancel() }
        }
    }

    private final class Once<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Swift.Result<T, Error>, Never>?
        init(_ continuation: CheckedContinuation<Swift.Result<T, Error>, Never>) { self.continuation = continuation }
        func finish(_ result: Swift.Result<T, Error>) { lock.withLock { let c = continuation; continuation = nil; return c }?.resume(returning: result) }
    }
}
