import Foundation

public struct ACPError: Error, LocalizedError, Sendable {
    public var code: Int
    public var message: String
    public var errorDescription: String? { message }
    public init(code: Int = -32000, message: String) { self.code = code; self.message = message }
}

/// A JSON-RPC 2.0 connection to an Agent Client Protocol agent over a child process's stdio
/// (newline-delimited JSON).
public actor ACPConnection {
    public typealias NotificationHandler = @Sendable (String, JSONValue) async -> Void
    /// Answers requests the agent makes of us, such as `session/request_permission`.
    public typealias RequestHandler = @Sendable (String, JSONValue) async -> Result<JSONValue, ACPError>

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var stderrTail = ""
    private var closed = false

    private let onNotification: NotificationHandler
    private let onRequest: RequestHandler
    private let onExit: @Sendable (String) -> Void

    public init(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        onNotification: @escaping NotificationHandler,
        onRequest: @escaping RequestHandler,
        onExit: @escaping @Sendable (String) -> Void
    ) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingDirectory
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        self.onNotification = onNotification
        self.onRequest = onRequest
        self.onExit = onExit
    }

    public func start() throws {
        // Lines are split as bytes arrive and delivered in order through a stream.
        // (`FileHandle.bytes.lines` can hold data back on a live pipe.)
        let (lines, continuation) = AsyncStream.makeStream(of: String.self)
        let splitter = LineSplitter { continuation.yield($0) }
        let out = stdoutPipe.fileHandleForReading
        out.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                splitter.flush()
                continuation.finish()
            } else {
                splitter.append(data)
            }
        }
        let errSplitter = LineSplitter { [weak self] line in Task { await self?.appendStderr(line) } }
        let err = stderrPipe.fileHandleForReading
        err.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { errSplitter.append(data) }
        }
        try process.run()
        Task { [weak self] in
            for await line in lines { await self?.handle(line: line) }
            await self?.finish()
        }
    }

    public func stop() {
        guard !closed else { return }
        closed = true
        if process.isRunning { process.terminate() }
        failAll(ACPError(message: String(localized: "The assistant was stopped.")))
    }

    // MARK: Sending

    public func request(_ method: String, _ params: JSONValue = [:]) async throws -> JSONValue {
        guard !closed else { throw ACPError(message: String(localized: "The assistant is not running.")) }
        let id = nextID
        nextID += 1
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            write(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params])
        }
    }

    public func notify(_ method: String, _ params: JSONValue = [:]) {
        write(["jsonrpc": "2.0", "method": .string(method), "params": params])
    }

    private func respond(id: JSONValue, _ result: Result<JSONValue, ACPError>) {
        switch result {
        case .success(let value):
            write(["jsonrpc": "2.0", "id": id, "result": value])
        case .failure(let error):
            write(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(error.code)), "message": .string(error.message)]])
        }
    }

    private func write(_ message: JSONValue) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        try? stdinPipe.fileHandleForWriting.write(contentsOf: data + Data("\n".utf8))
    }

    // MARK: Receiving

    private func handle(line: String) async {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { return }
        let method = message["method"]?.string
        let id = message["id"]

        if let method, let id {
            let params = message["params"] ?? .null
            let handler = onRequest
            Task { [weak self] in
                let result = await handler(method, params)
                await self?.respond(id: id, result)
            }
        } else if let method {
            // The next line can finish the prompt. Apply this update before resuming its waiter.
            await onNotification(method, message["params"] ?? .null)
        } else if let key = message["id"]?.int, let continuation = pending.removeValue(forKey: key) {
            if let error = message["error"] {
                continuation.resume(throwing: ACPError(code: error["code"]?.int ?? -32000, message: error["message"]?.string ?? "Unknown error"))
            } else {
                continuation.resume(returning: message["result"] ?? .null)
            }
        }
    }

    private func appendStderr(_ line: String) {
        stderrTail = String((stderrTail + line + "\n").suffix(2000))
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        let reason = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        failAll(ACPError(message: reason.isEmpty ? "The assistant stopped unexpectedly." : reason))
        onExit(reason)
    }

    private func failAll(_ error: Error) {
        let all = pending
        pending = [:]
        for (_, continuation) in all { continuation.resume(throwing: error) }
    }
}

/// Turns a stream of byte chunks into lines. Safe to call from the file handle's callback queue.
private final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let emit: @Sendable (String) -> Void

    init(emit: @escaping @Sendable (String) -> Void) { self.emit = emit }

    func append(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        lock.unlock()
        lines.forEach(emit)
    }

    func flush() {
        lock.lock()
        let rest = buffer
        buffer = Data()
        lock.unlock()
        if !rest.isEmpty { emit(String(decoding: rest, as: UTF8.self)) }
    }
}
