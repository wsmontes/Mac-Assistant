import Foundation
import Darwin

public struct ProcessOutput: Sendable {
    public var stdout: Data
    public var stderr: Data
    public var terminationStatus: Int32
    public var terminationReason: Process.TerminationReason
    public var timedOut: Bool
    public var outputTruncated: Bool

    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
    public var combinedText: String {
        let out = stdoutText, err = stderrText
        if out.isEmpty { return err }
        if err.isEmpty { return out }
        return out + (out.hasSuffix("\n") ? "" : "\n") + err
    }
}

public enum ProcessRunnerError: LocalizedError {
    case launch(String)
    case timedOut(TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .launch(let message): return message
        case .timedOut(let seconds): return "Process did not finish within \(Int(seconds)) seconds."
        }
    }
}

/// Runs one executable without a shell, draining stdout and stderr concurrently so neither pipe can
/// fill and deadlock. Supports stdin, output caps, timeout, and Swift task cancellation (SIGTERM then SIGKILL).
public enum ProcessRunner {
    public static func run(executable: URL, arguments: [String], directory: URL? = nil,
                           environment: [String: String]? = nil, stdin: Data? = nil,
                           timeout: TimeInterval? = nil, maxOutputBytes: Int = 1_000_000) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe(), errPipe = Pipe(), inPipe = stdin == nil ? nil : Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        if let inPipe { process.standardInput = inPipe }

        let outCollector = LimitedCollector(limit: maxOutputBytes)
        let errCollector = LimitedCollector(limit: maxOutputBytes)
        let readers = DispatchGroup()
        let readerQueue = DispatchQueue(label: "mac-assistant.process-readers", attributes: .concurrent)
        let signal = ExitSignal()
        process.terminationHandler = { _ in signal.fire() }

        do {
            try process.run()
        } catch {
            throw ProcessRunnerError.launch("Could not start \(executable.lastPathComponent): \(error.localizedDescription)")
        }
        let escalation = TerminationEscalation(process: process)
        // The child owns its duplicated pipe ends now; close the parent's write ends so readers see EOF.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        if let inPipe, let stdin {
            let handle = inPipe.fileHandleForWriting
            DispatchQueue.global(qos: .utility).async {
                try? handle.write(contentsOf: stdin)
                try? handle.close()
            }
        }
        startReader(outPipe.fileHandleForReading, collector: outCollector, group: readers, queue: readerQueue)
        startReader(errPipe.fileHandleForReading, collector: errCollector, group: readers, queue: readerQueue)

        let timeoutBox = TimeoutFlag()
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await signal.wait()
                }
                if let timeout, timeout > 0 {
                    group.addTask {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        } catch {
                            return
                        }
                        guard !Task.isCancelled else { return }
                        timeoutBox.set()
                        escalation.terminate()
                    }
                }
                await group.next()
                group.cancelAll()
            }
        } onCancel: {
            escalation.terminate()
        }

        // Wait for the process to really exit; cancel/timeout may need escalation to SIGKILL.
        if process.isRunning || timeoutBox.value || Task.isCancelled {
            escalation.terminate()
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning, Date() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            await signal.wait()
            escalation.cancel()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            readers.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
        if Task.isCancelled { throw CancellationError() }
        return ProcessOutput(stdout: outCollector.value, stderr: errCollector.value,
                             terminationStatus: process.terminationStatus, terminationReason: process.terminationReason,
                             timedOut: timeoutBox.value, outputTruncated: outCollector.truncated || errCollector.truncated)
    }

    /// Blocking variant for synchronous code paths (git setup/sync). The work still runs off the caller's thread.
    public static func runSync(executable: URL, arguments: [String], directory: URL? = nil,
                               environment: [String: String]? = nil, stdin: Data? = nil,
                               timeout: TimeInterval? = 120, maxOutputBytes: Int = 1_000_000) throws -> ProcessOutput {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<ProcessOutput>()
        Task.detached {
            do {
                let output = try await run(executable: executable, arguments: arguments, directory: directory,
                                           environment: environment, stdin: stdin, timeout: timeout, maxOutputBytes: maxOutputBytes)
                box.set(.success(output))
            } catch {
                box.set(.failure(error))
            }
            semaphore.signal()
        }
        semaphore.wait()
        switch box.value {
        case .success(let output): return output
        case .failure(let error): throw error
        case nil: throw ProcessRunnerError.launch("Process did not return a result.")
        }
    }

    private static func startReader(_ handle: FileHandle, collector: LimitedCollector, group: DispatchGroup, queue: DispatchQueue) {
        group.enter()
        queue.async {
            defer { group.leave(); try? handle.close() }
            while true {
                let chunk: Data?
                do { chunk = try handle.read(upToCount: 65_536) } catch { break }
                guard let chunk, !chunk.isEmpty else { break }
                collector.append(chunk)
            }
        }
    }

}

/// Sends SIGTERM and schedules one SIGKILL escalation, cancelled when the process exits.
/// Always checks the child `Process` (not only the numeric pid) before killing.
private final class TerminationEscalation: @unchecked Sendable {
    private let process: Process
    private let pid: Int32
    private let lock = NSLock()
    private var scheduled: DispatchWorkItem?
    private var finished = false

    init(process: Process) {
        self.process = process
        self.pid = process.processIdentifier
    }

    func terminate() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        let alreadyScheduled = scheduled != nil
        if !alreadyScheduled {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let shouldKill = !self.finished && self.process.isRunning
                self.lock.unlock()
                if shouldKill { kill(self.pid, SIGKILL) }
            }
            scheduled = item
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: item)
        }
        lock.unlock()
        if process.isRunning { process.terminate() }
    }

    func cancel() {
        lock.lock()
        finished = true
        let item = scheduled
        scheduled = nil
        lock.unlock()
        item?.cancel()
    }
}

private final class LimitedCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var wasTruncated = false

    init(limit: Int) { self.limit = max(0, limit) }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        let remaining = limit - data.count
        if remaining <= 0 {
            if !chunk.isEmpty { wasTruncated = true }
            return
        }
        if chunk.count <= remaining {
            data.append(chunk)
        } else {
            data.append(chunk.prefix(remaining))
            wasTruncated = true
        }
    }

    var value: Data { lock.lock(); defer { lock.unlock() }; return data }
    var truncated: Bool { lock.lock(); defer { lock.unlock() }; return wasTruncated }
}

private final class ExitSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume()
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func fire() {
        lock.lock()
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

private final class ResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<Value, Error>?
    func set(_ value: Result<Value, Error>) { lock.lock(); stored = value; lock.unlock() }
    var value: Result<Value, Error>? { lock.lock(); defer { lock.unlock() }; return stored }
}
