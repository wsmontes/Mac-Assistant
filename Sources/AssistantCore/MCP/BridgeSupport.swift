import Foundation

/// Cooperative agent identity used by the bridge tools. The shared bearer token proves "a local agent",
/// not which agent; `from` scopes tasks and records memory provenance, and cannot be verified cryptographically.
public enum AgentScope {
    public static func normalize(_ name: String?) -> String {
        let filtered = (name ?? "").lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == " " }
        let trimmed = filtered.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24)
        return trimmed.isEmpty ? "external" : String(trimmed)
    }

    public static func canAccess(taskOrigin: String?, agent: String) -> Bool {
        guard let taskOrigin else { return false }
        return taskOrigin == normalize(agent)
    }
}

/// Shared, testable pieces of `assistant-mcp --bridge`: reading the app endpoint, authenticated HTTP calls,
/// and turning whatever the app returned into a valid JSON-RPC response.
public enum BridgeSupport {
    public struct Endpoint: Equatable, Sendable {
        public var url: URL
        public var token: String
    }

    public enum PostResult: Sendable {
        case response(status: Int, body: Data)
        case failure(String)
    }

    public static func endpoint(from data: Data) -> Endpoint? {
        guard let info = try? JSONDecoder().decode(JSONValue.self, from: data),
              let rawURL = info["url"]?.string, let url = URL(string: rawURL),
              url.scheme == "http", let host = url.host?.lowercased(), ["127.0.0.1", "localhost", "::1"].contains(host),
              let token = info["token"]?.string, token.count >= 16 else { return nil }
        return Endpoint(url: url, token: token)
    }

    public static func endpoint(at file: URL) -> Endpoint? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return endpoint(from: data)
    }

    /// Synchronous HTTP POST with a bounded timeout, isolated URLSession and no forced unwrap.
    public static func post(_ body: Data, to endpoint: Endpoint, timeout: TimeInterval) -> PostResult {
        var request = URLRequest(url: endpoint.url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)

        let lock = NSLock()
        var result: PostResult = .failure("No response received.")
        let done = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            lock.lock()
            if let error {
                result = .failure(error.localizedDescription)
            } else if let http = response as? HTTPURLResponse {
                result = .response(status: http.statusCode, body: data ?? Data())
            } else {
                result = .failure("Invalid response from Mac Assistant.")
            }
            lock.unlock()
            done.signal()
        }
        task.resume()
        let wait = done.wait(timeout: .now() + timeout + 1)
        if wait == .timedOut {
            task.cancel()
            session.invalidateAndCancel()
            return .failure("Timed out after \(Int(timeout))s.")
        }
        session.finishTasksAndInvalidate()
        lock.lock(); defer { lock.unlock() }
        return result
    }

    /// Ensures the stdio side only ever receives a valid JSON-RPC response with the matching id.
    /// An HTTP error, malformed body or mismatched id becomes a JSON-RPC error instead of raw bytes.
    public static func response(for id: JSONValue, post: PostResult, requestMethod: String? = nil) -> JSONValue? {
        switch post {
        case .failure(let message):
            return JSONRPC.error(id: id, code: -32000, message: "Mac Assistant is not reachable: \(message)")
        case .response(let status, let data):
            guard (200..<300).contains(status) || status == 400 || status == 404 || status == 405 || status == 413 || status == 501 || status == 401 else {
                return JSONRPC.error(id: id, code: -32002, message: "Mac Assistant returned HTTP \(status).")
            }
            if status == 401 {
                return JSONRPC.error(id: id, code: -32001, message: "Mac Assistant rejected the bridge token. Open Mac Assistant and reconnect.")
            }
            guard let message = try? JSONDecoder().decode(JSONValue.self, from: data), let object = message.object else {
                return JSONRPC.error(id: id, code: -32002, message: "Mac Assistant returned a non-JSON response (HTTP \(status)).")
            }
            guard object["jsonrpc"]?.string == "2.0" else {
                return JSONRPC.error(id: id, code: -32002, message: "Mac Assistant returned an invalid JSON-RPC message (HTTP \(status)).")
            }
            if let responseID = object["id"], responseID != id {
                return JSONRPC.error(id: id, code: -32002, message: "Mac Assistant answered a different request id.")
            }
            if object["result"] == nil && object["error"] == nil {
                return JSONRPC.error(id: id, code: -32002, message: "Mac Assistant response has neither result nor error.")
            }
            return message
        }
    }

    public static func probe(_ endpoint: Endpoint, timeout: TimeInterval = 2) -> Bool {
        let ping = Data(#"{"jsonrpc":"2.0","id":"bridge-probe","method":"ping"}"#.utf8)
        guard case .response(let status, let data) = post(ping, to: endpoint, timeout: timeout), status == 200,
              let message = try? JSONDecoder().decode(JSONValue.self, from: data),
              message["jsonrpc"]?.string == "2.0", message["id"]?.string == "bridge-probe",
              message["result"] != nil else { return false }
        return true
    }

    /// Structured connection diagnostic for `assistant-mcp --bridge-check` and failure logs.
    public static func diagnose(endpoint: Endpoint?, probeTimeout: TimeInterval = 2) -> JSONValue {
        guard let endpoint else {
            return ["reachable": false, "error": "bridge.json is missing, unreadable or invalid (expected loopback url and token)."]
        }
        let ping = Data(#"{"jsonrpc":"2.0","id":"bridge-probe","method":"ping"}"#.utf8)
        switch post(ping, to: endpoint, timeout: probeTimeout) {
        case .failure(let message):
            return ["url": .string(endpoint.url.absoluteString), "tokenConfigured": true, "reachable": false, "error": .string(message)]
        case .response(let status, let data):
            let valid = status == 200 && (try? JSONDecoder().decode(JSONValue.self, from: data))?["result"] != nil
            return ["url": .string(endpoint.url.absoluteString), "tokenConfigured": true, "reachable": .bool(valid),
                    "status": .number(Double(status)), "validJSONRPC": .bool(valid)]
        }
    }
}
