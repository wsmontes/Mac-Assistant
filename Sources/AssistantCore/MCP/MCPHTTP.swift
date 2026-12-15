import Foundation
import Network

// MARK: HTTP parsing with hard limits

public struct HTTPRequestMessage: Sendable, Equatable {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data
}

public enum HTTPParseResult: Sendable, Equatable {
    case incomplete
    case request(HTTPRequestMessage, consumed: Int)
    case failure(status: Int, code: Int, message: String)
}

/// Parses one HTTP/1.1 request from a growing buffer. Every dimension is bounded so a local
/// client cannot make the bridge allocate without limit.
public enum HTTPRequestParser {
    public static let defaultMaxHeaderBytes = 16_384
    public static let defaultMaxBodyBytes = 4 * 1024 * 1024

    public static func parse(_ data: Data, maxHeaderBytes: Int = defaultMaxHeaderBytes,
                             maxBodyBytes: Int = defaultMaxBodyBytes) -> HTTPParseResult {
        let terminator = Data("\r\n\r\n".utf8)
        guard let end = data.range(of: terminator) else {
            if data.count > maxHeaderBytes {
                return .failure(status: 431, code: -32700, message: "Request headers are too large.")
            }
            return .incomplete
        }
        if end.lowerBound > maxHeaderBytes {
            return .failure(status: 431, code: -32700, message: "Request headers are too large.")
        }
        let headerData = data[..<end.lowerBound]
        let head = String(decoding: headerData, as: UTF8.self).components(separatedBy: "\r\n")
        guard let requestLine = head.first else {
            return .failure(status: 400, code: -32600, message: "Malformed HTTP request.")
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else {
            return .failure(status: 400, code: -32600, message: "Malformed HTTP request line.")
        }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .failure(status: 400, code: -32600, message: "Malformed HTTP header.")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return .failure(status: 400, code: -32600, message: "Malformed HTTP header.") }
            if name == "content-length", let existing = headers[name], existing != value {
                return .failure(status: 400, code: -32600, message: "Conflicting Content-Length headers.")
            }
            headers[name] = value
        }
        if let encoding = headers["transfer-encoding"], encoding.lowercased() != "identity" {
            return .failure(status: 501, code: -32600, message: "Transfer-Encoding is not supported.")
        }
        var length = 0
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.allSatisfy(\.isNumber), let parsed = Int(raw) else {
                return .failure(status: 400, code: -32600, message: "Invalid Content-Length.")
            }
            length = parsed
        }
        guard length <= maxBodyBytes else {
            return .failure(status: 413, code: -32600, message: "Request body is too large.")
        }
        let bodyStart = end.upperBound
        guard data.count - bodyStart >= length else { return .incomplete }
        let bodyEnd = bodyStart + length
        let body = Data(data[bodyStart..<bodyEnd])
        let request = HTTPRequestMessage(method: parts[0].uppercased(), path: parts[1], headers: headers, body: body)
        return .request(request, consumed: bodyEnd)
    }
}

// MARK: JSON-RPC helpers

public enum JSONRPC {
    public static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    public static func error(id: JSONValue = .null, code: Int, message: String, data: JSONValue? = nil) -> JSONValue {
        var error: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
        if let data { error["data"] = data }
        return ["jsonrpc": "2.0", "id": id, "error": .object(error)]
    }

    public static func encoded(_ value: JSONValue) -> Data {
        Data((value.serialized() + "\n").utf8)
    }
}

// MARK: Loopback MCP/HTTP server

/// A small MCP server (JSON over HTTP, loopback only, bearer token) embedded in the app.
/// Every response is a valid JSON-RPC message; parser errors, auth failures and timeouts included.
public final class ConductorServer: @unchecked Sendable {
    public struct Diagnostics: Sendable {
        public var port: UInt16
        public var acceptedConnections: Int
        public var activeConnections: Int
        public var requests: Int
        public var completedRequests: Int
        public var failedRequests: Int
        public var unauthorizedRequests: Int
        public var timeouts: Int
        public var lastError: String?

        public var json: JSONValue {
            ["port": .number(Double(port)), "acceptedConnections": .number(Double(acceptedConnections)),
             "activeConnections": .number(Double(activeConnections)), "requests": .number(Double(requests)),
             "completedRequests": .number(Double(completedRequests)), "failedRequests": .number(Double(failedRequests)),
             "unauthorizedRequests": .number(Double(unauthorizedRequests)), "timeouts": .number(Double(timeouts)),
             "lastError": lastError.map { .string($0) } ?? .null]
        }
    }

    public let token: String
    public let name: String
    private let preferredPort: UInt16?
    private let tools: [JSONValue]
    private let call: @Sendable (String, JSONValue) async -> JSONValue
    public let maxHeaderBytes: Int
    public let maxBodyBytes: Int
    public let requestTimeout: TimeInterval

    private let queue = DispatchQueue(label: "mac-assistant.mcp-server")
    private let stateLock = NSLock()
    private var listener: NWListener?
    public private(set) var port: UInt16 = 0
    private var acceptedConnections = 0
    private var activeConnections = 0
    private var requests = 0
    private var completedRequests = 0
    private var failedRequests = 0
    private var unauthorizedRequests = 0
    private var timeouts = 0
    private var lastError: String?

    public init(name: String = "conductor", token: String = UUID().uuidString, preferredPort: UInt16? = nil,
                tools: [JSONValue], maxHeaderBytes: Int = HTTPRequestParser.defaultMaxHeaderBytes,
                maxBodyBytes: Int = HTTPRequestParser.defaultMaxBodyBytes, requestTimeout: TimeInterval = 630,
                call: @escaping @Sendable (String, JSONValue) async -> JSONValue) {
        self.name = name
        self.token = token
        self.preferredPort = preferredPort
        self.tools = tools
        self.maxHeaderBytes = maxHeaderBytes
        self.maxBodyBytes = maxBodyBytes
        self.requestTimeout = requestTimeout
        self.call = call
    }

    public var mcpServer: JSONValue {
        ["type": "http", "name": .string(name), "url": .string("http://127.0.0.1:\(port)/mcp"),
         "headers": [["name": "Authorization", "value": .string("Bearer \(token)")]]]
    }

    public var diagnostics: Diagnostics {
        stateLock.lock(); defer { stateLock.unlock() }
        return Diagnostics(port: port, acceptedConnections: acceptedConnections, activeConnections: activeConnections,
                           requests: requests, completedRequests: completedRequests, failedRequests: failedRequests,
                           unauthorizedRequests: unauthorizedRequests, timeouts: timeouts, lastError: lastError)
    }

    public func start() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        // A fixed port keeps configured clients working across launches; if it is taken, any free port will do.
        let listener = try preferredPort.flatMap { port in NWEndpoint.Port(rawValue: port).flatMap { try? NWListener(using: parameters, on: $0) } }
            ?? NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            nonisolated(unsafe) var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready: resumed = true; continuation.resume()
                case .failed(let error): resumed = true; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        let boundPort = listener.port?.rawValue ?? 0
        bump { $0.port = boundPort }
        self.listener = listener
    }

    private func bump(_ update: (ConductorServer) -> Void) {
        stateLock.lock()
        update(self)
        stateLock.unlock()
    }

    private func noteError(_ message: String) {
        stateLock.lock()
        lastError = message
        stateLock.unlock()
    }

    // MARK: Connections

    private final class ConnectionContext: @unchecked Sendable {
        let connection: NWConnection
        let queue: DispatchQueue
        let onClose: @Sendable () -> Void
        private let sendQueue: DispatchQueue
        private let lock = NSLock()
        private var closed = false
        private var tasks: [UUID: Task<Void, Never>] = [:]

        init(connection: NWConnection, queue: DispatchQueue, onClose: @escaping @Sendable () -> Void) {
            self.connection = connection
            self.queue = queue
            self.onClose = onClose
            self.sendQueue = DispatchQueue(label: "mac-assistant.mcp-write")
        }

        func send(_ data: Data, close: Bool = false) {
            sendQueue.async { [weak self] in
                guard let self else { return }
                self.connection.send(content: data, completion: .contentProcessed { _ in
                    if close { self.close() }
                })
            }
        }

        func add(_ id: UUID, _ task: Task<Void, Never>) {
            lock.lock()
            if closed {
                lock.unlock()
                task.cancel()
                return
            }
            tasks[id] = task
            lock.unlock()
        }

        func finish(_ id: UUID) {
            lock.lock()
            tasks.removeValue(forKey: id)
            lock.unlock()
        }

        func close() {
            lock.lock()
            guard !closed else { lock.unlock(); return }
            closed = true
            let pending = Array(tasks.values)
            tasks.removeAll()
            lock.unlock()
            pending.forEach { $0.cancel() }
            connection.cancel()
            onClose()
        }
    }

    private func serve(_ connection: NWConnection) {
        bump { $0.acceptedConnections += 1; $0.activeConnections += 1 }
        let context = ConnectionContext(connection: connection, queue: queue) { [weak self] in
            self?.bump { $0.activeConnections = max(0, $0.activeConnections - 1) }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed(let error):
                self.noteError("connection failed: \(error.localizedDescription)")
                context.close()
            case .cancelled:
                context.close()
            default: break
            }
        }
        connection.start(queue: queue)
        receive(context, buffer: Data())
    }

    private func receive(_ context: ConnectionContext, buffer: Data) {
        context.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { context.close(); return }
            var buffer = buffer
            if let data, !data.isEmpty { buffer.append(data) }
            if let error {
                self.noteError("receive: \(error.localizedDescription)")
                context.close()
                return
            }
            while true {
                switch HTTPRequestParser.parse(buffer, maxHeaderBytes: self.maxHeaderBytes, maxBodyBytes: self.maxBodyBytes) {
                case .incomplete:
                    if buffer.count > self.maxHeaderBytes + self.maxBodyBytes {
                        let body = JSONRPC.error(code: -32600, message: "Request is too large.")
                        context.send(self.httpResponse(status: 413, body: body, close: true).encoded(), close: true)
                    } else if isComplete {
                        context.close()
                    } else {
                        self.receive(context, buffer: buffer)
                    }
                    return
                case .failure(let status, let code, let message):
                    self.bump { $0.failedRequests += 1 }
                    self.noteError(message)
                    let body = JSONRPC.error(code: code, message: message)
                    context.send(self.httpResponse(status: status, body: body, close: true).encoded(), close: true)
                    return
                case .request(let request, let consumed):
                    buffer = Data(buffer.dropFirst(consumed))
                    self.handle(request, context: context)
                    if buffer.isEmpty { break }
                }
            }
            if buffer.isEmpty {
                if isComplete { context.close() } else { self.receive(context, buffer: buffer) }
            }
        }
    }

    private func handle(_ request: HTTPRequestMessage, context: ConnectionContext) {
        bump { $0.requests += 1 }

        let bearer = request.headers["authorization"].flatMap { header -> String? in
            let prefix = "bearer "
            guard header.lowercased().hasPrefix(prefix) else { return nil }
            return String(header.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        guard let bearer, Self.constantTimeEquals(bearer, token) else {
            bump { $0.unauthorizedRequests += 1; $0.failedRequests += 1 }
            noteError("unauthorized request")
            let body = JSONRPC.error(code: -32001, message: "Unauthorized.")
            var response = httpResponse(status: 401, body: body, close: true)
            response.headers["WWW-Authenticate"] = "Bearer"
            context.send(response.encoded(), close: true)
            return
        }
        guard request.method == "POST" else {
            bump { $0.failedRequests += 1 }
            let body = JSONRPC.error(code: -32600, message: "Only POST is supported.")
            var response = httpResponse(status: 405, body: body)
            response.headers["Allow"] = "POST"
            context.send(response.encoded())
            return
        }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: request.body), let object = message.object else {
            bump { $0.failedRequests += 1 }
            noteError("parse error")
            let body = JSONRPC.error(code: -32700, message: "Parse error: body must be a JSON object.")
            context.send(httpResponse(status: 400, body: body, close: true).encoded(), close: true)
            return
        }
        guard object["jsonrpc"]?.string == "2.0" else {
            bump { $0.failedRequests += 1 }
            let id = object["id"] ?? .null
            let body = JSONRPC.error(id: id, code: -32600, message: "Invalid Request: jsonrpc must be \"2.0\".")
            context.send(httpResponse(status: 400, body: body).encoded())
            return
        }
        let hasID = object["id"] != nil
        let id = object["id"] ?? .null
        guard let method = object["method"]?.string else {
            if !hasID {
                let empty = httpResponse(status: 202, body: nil)
                context.send(empty.encoded())
                return
            }
            bump { $0.failedRequests += 1 }
            let body = JSONRPC.error(id: id, code: -32600, message: "Invalid Request: method is required.")
            context.send(httpResponse(status: 400, body: body).encoded())
            return
        }
        // Notifications have no id and get no JSON-RPC response.
        guard hasID else {
            context.send(httpResponse(status: 202, body: nil).encoded())
            return
        }
        let params = object["params"] ?? .null

        switch method {
        case "initialize":
            let version = params["protocolVersion"] ?? "2024-11-05"
            let result: JSONValue = ["protocolVersion": version, "capabilities": ["tools": [:]],
                                     "serverInfo": ["name": .string(name), "version": "1"]]
            completed(context, JSONRPC.result(id: id, result))
        case "ping":
            completed(context, JSONRPC.result(id: id, [:]))
        case "tools/list":
            completed(context, JSONRPC.result(id: id, ["tools": .array(tools)]))
        case "tools/call":
            guard let toolName = params["name"]?.string, !toolName.isEmpty else {
                bump { $0.failedRequests += 1 }
                completed(context, JSONRPC.error(id: id, code: -32602, message: "Invalid params: name is required."))
                return
            }
            let rawArguments = params["arguments"] ?? [:]
            guard rawArguments.object != nil else {
                bump { $0.failedRequests += 1 }
                completed(context, JSONRPC.error(id: id, code: -32602, message: "Invalid params: arguments must be an object."))
                return
            }
            let token = UUID()
            let callTask = Task { [weak self] in
                defer { context.finish(token) }
                guard let self else { return }
                let timeout = self.requestTimeout
                let outcome = await Self.withTimeout(seconds: timeout) {
                    await self.call(toolName, rawArguments)
                }
                switch outcome {
                case .success(let result):
                    let failed = result["error"] != nil
                    self.bump { $0.completedRequests += 1; if failed { $0.failedRequests += 1 } }
                    let payload: JSONValue = ["content": [["type": "text", "text": .string(result.serialized())]], "isError": .bool(failed)]
                    self.reply(context, JSONRPC.result(id: id, payload))
                case .timedOut:
                    self.bump { $0.timeouts += 1; $0.failedRequests += 1 }
                    self.noteError("tool \(toolName) timed out after \(timeout)s")
                    self.reply(context, JSONRPC.error(id: id, code: -32000, message: "Tool call timed out after \(timeout)s."))
                }
            }
            context.add(token, callTask)
        default:
            bump { $0.failedRequests += 1 }
            completed(context, JSONRPC.error(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    private func reply(_ context: ConnectionContext, _ message: JSONValue) {
        context.send(httpResponse(status: 200, body: message).encoded())
    }

    private func completed(_ context: ConnectionContext, _ message: JSONValue) {
        bump { $0.completedRequests += 1 }
        reply(context, message)
    }

    private struct HTTPResponse {
        var status: Int
        var body: Data?
        var headers: [String: String]
        func encoded() -> Data {
            var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
            for (name, value) in headers.sorted(by: { $0.key < $1.key }) { text += "\(name): \(value)\r\n" }
            if let body { text += "Content-Length: \(body.count)\r\n" }
            else { text += "Content-Length: 0\r\n" }
            text += "\r\n"
            var data = Data(text.utf8)
            if let body { data.append(body) }
            return data
        }
        static func reason(_ status: Int) -> String {
            switch status {
            case 200: return "OK"
            case 202: return "Accepted"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 405: return "Method Not Allowed"
            case 413: return "Payload Too Large"
            case 431: return "Request Header Fields Too Large"
            case 501: return "Not Implemented"
            default: return "Error"
            }
        }
    }

    private func httpResponse(status: Int, body: JSONValue?, close: Bool = false) -> HTTPResponse {
        var headers = ["Content-Type": "application/json", "Connection": close ? "close" : "keep-alive"]
        if body == nil { headers["Content-Type"] = "application/json" }
        return HTTPResponse(status: status, body: body.map(JSONRPC.encoded), headers: headers)
    }

    private enum TimeoutOutcome<Value: Sendable>: Sendable {
        case success(Value)
        case timedOut
    }

    private final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<TimeoutOutcome<Value>, Never>?

        init(_ continuation: CheckedContinuation<TimeoutOutcome<Value>, Never>) { self.continuation = continuation }

        func resume(_ outcome: TimeoutOutcome<Value>) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: outcome)
        }
    }

    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        func set(_ task: Task<Void, Never>) { lock.lock(); self.task = task; lock.unlock() }
        func cancel() { lock.lock(); let task = self.task; lock.unlock(); task?.cancel() }
    }

    private static func withTimeout<T: Sendable>(seconds: TimeInterval, _ operation: @escaping @Sendable () async -> T) async -> TimeoutOutcome<T> {
        guard seconds > 0 else { return .success(await operation()) }
        return await withCheckedContinuation { (continuation: CheckedContinuation<TimeoutOutcome<T>, Never>) in
            let once = ResumeOnce(continuation)
            let workBox = TaskBox()
            let timeoutTask = Task {
                let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)
                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                workBox.cancel()
                once.resume(.timedOut)
            }
            let work = Task {
                let value = await operation()
                timeoutTask.cancel()
                once.resume(.success(value))
            }
            workBox.set(work)
        }
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let left = Array(a.utf8), right = Array(b.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices { difference |= left[index] ^ right[index] }
        return difference == 0
    }
}
