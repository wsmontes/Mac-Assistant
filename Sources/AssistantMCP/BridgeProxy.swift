import Foundation
import AssistantCore

/// `assistant-mcp --bridge`: a stdio MCP server that forwards messages to the running Mac Assistant app.
/// Requests are forwarded concurrently (bounded), stdout writes are serialized, and every response
/// emitted here is a valid JSON-RPC message with the matching id.
enum BridgeProxy {
    private static let infoFile: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MacAssistant/bridge.json")
    private static let endpointLock = NSLock()
    private static var current: BridgeSupport.Endpoint?
    private static var lastLaunchAttempt: Date?
    private static let outputLock = NSLock()
    private static let maxInFlight = 8

    private static func log(_ text: String) {
        FileHandle.standardError.write(Data(("[assistant-mcp --bridge] " + text + "\n").utf8))
    }

    private static func emit(_ message: JSONValue) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        outputLock.lock()
        defer { outputLock.unlock() }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    private static func resetEndpoint() {
        endpointLock.lock()
        current = nil
        endpointLock.unlock()
    }

    /// Finds a working authenticated endpoint, opening the app if needed. Probes validate JSON-RPC, not just TCP.
    private static func ensureEndpoint() -> BridgeSupport.Endpoint? {
        endpointLock.lock()
        defer { endpointLock.unlock() }
        if let current { return current }
        if let endpoint = BridgeSupport.endpoint(at: infoFile), BridgeSupport.probe(endpoint) {
            current = endpoint
            return endpoint
        }
        let now = Date()
        if lastLaunchAttempt.map({ now.timeIntervalSince($0) > 5 }) ?? true {
            lastLaunchAttempt = now
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-g", "-b", "com.wsmontes.mac-assistant"]
            try? open.run()
            open.waitUntilExit()
        }
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval: 0.5)
            if let endpoint = BridgeSupport.endpoint(at: infoFile), BridgeSupport.probe(endpoint, timeout: 2) {
                current = endpoint
                return endpoint
            }
        }
        let diagnostic = BridgeSupport.diagnose(endpoint: BridgeSupport.endpoint(at: infoFile))
        log("no reachable app: \(diagnostic.serialized())")
        return nil
    }

    private static func forward(_ message: JSONValue, line: String, id: JSONValue?) {
        guard let endpoint = ensureEndpoint() else {
            if let id {
                emit(JSONRPC.error(id: id, code: -32000, message: "Mac Assistant is not running and could not be started. Open it and try again."))
            }
            return
        }
        let method = message["method"]?.string
        let timeout: TimeInterval = method == "tools/call" ? 650 : 15
        let result = BridgeSupport.post(Data(line.utf8), to: endpoint, timeout: timeout)
        switch result {
        case .response(let status, _):
            if status == 401 { resetEndpoint() }
        case .failure(let error):
            log("request failed: \(error)")
            resetEndpoint()
        }
        if let id, let response = BridgeSupport.response(for: id, post: result, requestMethod: method) {
            emit(response)
        }
    }

    private static func handle(line: String) {
        guard let data = line.data(using: .utf8), let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            emit(JSONRPC.error(code: -32700, message: "Parse error: invalid JSON."))
            return
        }
        if decoded.array != nil {
            emit(JSONRPC.error(code: -32600, message: "Invalid Request: batches are not supported."))
            return
        }
        guard let object = decoded.object else {
            emit(JSONRPC.error(code: -32600, message: "Invalid Request: expected a JSON object."))
            return
        }
        let hasID = object["id"] != nil
        let id = object["id"]
        guard object["jsonrpc"]?.string == "2.0" else {
            if let id { emit(JSONRPC.error(id: id, code: -32600, message: "Invalid Request: jsonrpc must be \"2.0\".")) }
            return
        }
        guard let method = object["method"]?.string, !method.isEmpty else {
            if let id { emit(JSONRPC.error(id: id, code: -32600, message: "Invalid Request: method is required.")) }
            return
        }
        if !hasID {
            forward(decoded, line: line, id: nil)
            return
        }
        forward(decoded, line: line, id: id ?? .null)
    }

    static func run() -> Never {
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "mac-assistant.bridge-forward", attributes: .concurrent)
        let limit = DispatchSemaphore(value: maxInFlight)
        while let line = readLine(strippingNewline: true) {
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            guard let data = line.data(using: .utf8), let decoded = try? JSONDecoder().decode(JSONValue.self, from: data), decoded.object != nil else {
                if let data = line.data(using: .utf8), let decoded = try? JSONDecoder().decode(JSONValue.self, from: data), decoded.array != nil {
                    emit(JSONRPC.error(code: -32600, message: "Invalid Request: batches are not supported."))
                } else {
                    emit(JSONRPC.error(code: -32700, message: "Parse error: invalid JSON."))
                }
                continue
            }
            limit.wait()
            group.enter()
            queue.async {
                defer { limit.signal(); group.leave() }
                handle(line: line)
            }
        }
        group.wait()
        exit(0)
    }

    static func check() -> Never {
        let endpoint = BridgeSupport.endpoint(at: infoFile)
        let diagnostic = BridgeSupport.diagnose(endpoint: endpoint)
        let output = diagnostic.serialized(pretty: true)
        FileHandle.standardOutput.write(Data((output + "\n").utf8))
        exit(0)
    }
}
