import Foundation
import Network
import AssistantCore

/// A tiny MCP server (JSON over HTTP, loopback only, bearer token) that lives inside the app.
/// The voice conductor connects to it for its task tools, so a tool call reaches the app directly and gets an answer back.
final class ConductorServer: @unchecked Sendable {
    /// Whoever holds it may call the tools. The conductor gets a fresh one every launch; the agent bridge keeps its own on disk.
    let token: String
    let name: String
    private let preferredPort: UInt16?
    private(set) var port: UInt16 = 0
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "mac-assistant.mcp-server")
    private let tools: [JSONValue]
    private let call: @Sendable (String, JSONValue) async -> JSONValue

    init(name: String = "conductor", token: String = UUID().uuidString, preferredPort: UInt16? = nil, tools: [JSONValue],
         call: @escaping @Sendable (String, JSONValue) async -> JSONValue) {
        self.name = name
        self.token = token
        self.preferredPort = preferredPort
        self.tools = tools
        self.call = call
    }

    var mcpServer: JSONValue {
        ["type": "http", "name": .string(name), "url": .string("http://127.0.0.1:\(port)/mcp"),
         "headers": [["name": "Authorization", "value": .string("Bearer \(token)")]]]
    }

    func start() async throws {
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
        port = listener.port?.rawValue ?? 0
        self.listener = listener
    }

    // MARK: HTTP

    private struct Request { var method: String; var headers: [String: String]; var body: Data }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            while let (request, rest) = Self.parse(buffer) {
                buffer = rest
                handle(request, on: connection)
            }
            if error != nil || isComplete { connection.cancel(); return }
            receive(connection, buffer: buffer)
        }
    }

    private static func parse(_ data: Data) -> (Request, Data)? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard data.count - bodyStart >= length else { return nil }
        let request = Request(method: head.first?.split(separator: " ").first.map(String.init) ?? "", headers: headers,
                              body: data[bodyStart..<(bodyStart + length)])
        return (request, Data(data[(bodyStart + length)...]))
    }

    private func respond(_ connection: NWConnection, status: String, body: Data = Data()) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in })
    }

    private func handle(_ request: Request, on connection: NWConnection) {
        guard request.headers["authorization"] == "Bearer \(token)" else { return respond(connection, status: "401 Unauthorized") }
        guard request.method == "POST" else { return respond(connection, status: "405 Method Not Allowed") }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: request.body), let method = message["method"]?.string else {
            return respond(connection, status: "400 Bad Request")
        }
        guard let id = message["id"] else { return respond(connection, status: "202 Accepted") }

        func reply(_ result: JSONValue) {
            let body = JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).serialized()
            respond(connection, status: "200 OK", body: Data(body.utf8))
        }
        switch method {
        case "initialize":
            reply(["protocolVersion": message["params"]?["protocolVersion"] ?? "2025-03-26", "capabilities": ["tools": [:]],
                   "serverInfo": ["name": .string(name), "version": "1"]])
        case "ping":
            reply([:])
        case "tools/list":
            reply(["tools": .array(tools)])
        case "tools/call":
            let name = message["params"]?["name"]?.string ?? ""
            let arguments = message["params"]?["arguments"] ?? [:]
            Task {
                let result = await call(name, arguments)
                let failed = result["error"] != nil
                reply(["content": [["type": "text", "text": .string(result.serialized())]], "isError": .bool(failed)])
            }
        default:
            let body = JSONValue.object(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": .string("Method not found: \(method)")]]).serialized()
            respond(connection, status: "200 OK", body: Data(body.utf8))
        }
    }
}
