import XCTest
@testable import AssistantCore

final class MCPHTTPTests: XCTestCase {
    private func request(_ path: String = "/mcp", headers: [String: String] = [:], body: String = "") -> Data {
        var text = "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        var all = headers
        all["Content-Length"] = String(body.utf8.count)
        for (key, value) in all { text += "\(key): \(value)\r\n" }
        text += "\r\n\(body)"
        return Data(text.utf8)
    }

    func testParserHandlesFragmentationAndMultipleRequests() {
        let body = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        let full = request(body: body)
        XCTAssertEqual(HTTPRequestParser.parse(Data(full.prefix(10))), .incomplete)
        guard case .request(let parsed, let consumed) = HTTPRequestParser.parse(full) else { return XCTFail("expected a request") }
        XCTAssertEqual(parsed.method, "POST")
        XCTAssertEqual(parsed.path, "/mcp")
        XCTAssertEqual(parsed.headers["content-length"], String(body.utf8.count))
        XCTAssertEqual(String(decoding: parsed.body, as: UTF8.self), body)
        XCTAssertEqual(consumed, full.count)

        var two = request(body: #"{"id":1}"#)
        two.append(request("/other", body: #"{"id":2}"#))
        guard case .request(let first, let firstConsumed) = HTTPRequestParser.parse(two) else { return XCTFail("first") }
        XCTAssertEqual(first.path, "/mcp")
        guard case .request(let second, _) = HTTPRequestParser.parse(Data(two.dropFirst(firstConsumed))) else { return XCTFail("second") }
        XCTAssertEqual(second.path, "/other")
    }

    func testParserRejectsOversizedAndMalformedRequests() {
        let hugeHeader = Data(("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 300) + "\r\n\r\n").utf8)
        XCTAssertEqual(HTTPRequestParser.parse(hugeHeader, maxHeaderBytes: 100), .failure(status: 431, code: -32700, message: "Request headers are too large."))

        let hugeBody = request(body: String(repeating: "x", count: 200))
        guard case .failure(let status, let code, _) = HTTPRequestParser.parse(hugeBody, maxBodyBytes: 100) else { return XCTFail("body limit") }
        XCTAssertEqual(status, 413)
        XCTAssertEqual(code, -32600)

        let badLength = Data("POST /mcp HTTP/1.1\r\nContent-Length: nope\r\n\r\n".utf8)
        guard case .failure(let badStatus, _, _) = HTTPRequestParser.parse(badLength) else { return XCTFail("bad length") }
        XCTAssertEqual(badStatus, 400)

        let conflicting = Data("POST /mcp HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n{}".utf8)
        guard case .failure(let conflictStatus, _, _) = HTTPRequestParser.parse(conflicting) else { return XCTFail("conflict") }
        XCTAssertEqual(conflictStatus, 400)

        let chunked = Data("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        guard case .failure(let chunkStatus, _, _) = HTTPRequestParser.parse(chunked) else { return XCTFail("chunked") }
        XCTAssertEqual(chunkStatus, 501)

        let badLine = Data("BROKEN\r\n\r\n".utf8)
        guard case .failure(let lineStatus, _, _) = HTTPRequestParser.parse(badLine) else { return XCTFail("line") }
        XCTAssertEqual(lineStatus, 400)
    }
}

final class ConductorServerTests: XCTestCase {
    private func server(timeout: TimeInterval = 5,
                        call: @escaping @Sendable (String, JSONValue) async -> JSONValue) async throws -> ConductorServer {
        let server = ConductorServer(token: "secret-token-123456", tools: [["name": "echo"]],
                                     requestTimeout: timeout, call: call)
        try await server.start()
        return server
    }

    private func endpoint(_ server: ConductorServer, token: String? = nil) -> BridgeSupport.Endpoint {
        BridgeSupport.Endpoint(url: URL(string: "http://127.0.0.1:\(server.port)/mcp")!, token: token ?? server.token)
    }

    private func decode(_ post: BridgeSupport.PostResult) -> (status: Int, json: JSONValue)? {
        guard case .response(let status, let data) = post,
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return (status, json)
    }

    func testJSONRPCResponsesAreValidForSuccessErrorsAndNotifications() async throws {
        let server = try await server { name, args in
            if name == "echo" { return ["echo": args] }
            return ["error": "unknown tool"]
        }
        let base = endpoint(server)

        let ping = #"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#
        guard let (status, pong) = decode(BridgeSupport.post(Data(ping.utf8), to: base, timeout: 5)) else { return XCTFail("no ping response") }
        XCTAssertEqual(status, 200)
        XCTAssertEqual(pong["jsonrpc"]?.string, "2.0")
        XCTAssertEqual(pong["id"]?.string, "p1")
        XCTAssertNotNil(pong["result"])

        let list = #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#
        guard let (_, listed) = decode(BridgeSupport.post(Data(list.utf8), to: base, timeout: 5)) else { return XCTFail("no tools/list") }
        XCTAssertEqual(listed["result"]?["tools"]?[0]?["name"]?.string, "echo")

        let call = #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"x":7}}}"#
        guard let (_, called) = decode(BridgeSupport.post(Data(call.utf8), to: base, timeout: 5)) else { return XCTFail("no call") }
        XCTAssertEqual(called["id"]?.int, 3)
        XCTAssertEqual(called["result"]?["isError"]?.bool, false)

        let unknown = #"{"jsonrpc":"2.0","id":4,"method":"missing"}"#
        guard let (_, notFound) = decode(BridgeSupport.post(Data(unknown.utf8), to: base, timeout: 5)) else { return XCTFail("no error") }
        XCTAssertEqual(notFound["error"]?["code"]?.int, -32601)
        XCTAssertEqual(notFound["id"]?.int, 4)

        let notification = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        let accepted = BridgeSupport.post(Data(notification.utf8), to: base, timeout: 5)
        guard case .response(let notificationStatus, let notificationBody) = accepted else { return XCTFail("no notification response") }
        XCTAssertEqual(notificationStatus, 202)
        XCTAssertTrue(notificationBody.isEmpty, "notifications get no JSON-RPC response body")

        let parseError = BridgeSupport.post(Data("{not json".utf8), to: base, timeout: 5)
        guard let (badStatus, badJSON) = decode(parseError) else { return XCTFail("parse error is not JSON-RPC") }
        XCTAssertEqual(badStatus, 400)
        XCTAssertEqual(badJSON["jsonrpc"]?.string, "2.0")
        XCTAssertEqual(badJSON["error"]?["code"]?.int, -32700)
        XCTAssertEqual(badJSON["id"], JSONValue.null)

        let invalid = #"{"jsonrpc":"1.0","id":5,"method":"ping"}"#
        guard let (_, invalidJSON) = decode(BridgeSupport.post(Data(invalid.utf8), to: base, timeout: 5)) else { return XCTFail("invalid") }
        XCTAssertEqual(invalidJSON["error"]?["code"]?.int, -32600)
        XCTAssertEqual(invalidJSON["id"]?.int, 5)

        let wrongToken = BridgeSupport.post(Data(ping.utf8), to: endpoint(server, token: "wrong-token-123456"), timeout: 5)
        guard let (unauthorizedStatus, unauthorized) = decode(wrongToken) else { return XCTFail("401 body is not JSON-RPC") }
        XCTAssertEqual(unauthorizedStatus, 401)
        XCTAssertEqual(unauthorized["jsonrpc"]?.string, "2.0")
        XCTAssertEqual(unauthorized["error"]?["code"]?.int, -32001)
        XCTAssertEqual(unauthorized["id"], JSONValue.null)

        let diagnostics = server.diagnostics
        XCTAssertGreaterThanOrEqual(diagnostics.requests, 8)
        XCTAssertGreaterThanOrEqual(diagnostics.unauthorizedRequests, 1)
        XCTAssertGreaterThanOrEqual(diagnostics.failedRequests, 1)
    }

    func testToolTimeoutReturnsJSONRPCErrorAndIsCounted() async throws {
        let server = try await server(timeout: 0.2) { _, _ in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return ["late": true]
        }
        let body = #"{"jsonrpc":"2.0","id":"slow","method":"tools/call","params":{"name":"echo","arguments":{}}}"#
        let started = Date()
        guard let (status, json) = decode(BridgeSupport.post(Data(body.utf8), to: endpoint(server), timeout: 5)) else { return XCTFail("no timeout response") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "timeout must not wait for the stuck handler")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(json["id"]?.string, "slow")
        XCTAssertEqual(json["error"]?["code"]?.int, -32000)
        XCTAssertEqual(server.diagnostics.timeouts, 1)
    }

    func testConcurrentToolCallsGetTheirOwnResponses() async throws {
        let server = try await server { _, args in
            let delay = args["delay"]?.int ?? 0
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
            return ["value": args["value"] ?? .null]
        }
        let endpoint = endpoint(server)
        let lock = NSLock()
        var failures: [String] = []
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "mcp-concurrency", attributes: .concurrent)
        for index in 0..<8 {
            group.enter()
            queue.async {
                defer { group.leave() }
                let body = #"{"jsonrpc":"2.0","id":\#(index),"method":"tools/call","params":{"name":"echo","arguments":{"value":\#(index),"delay":\#((8 - index) * 20)}}}"#
                guard let (_, json) = self.decode(BridgeSupport.post(Data(body.utf8), to: endpoint, timeout: 5)) else {
                    lock.lock(); failures.append("no response for \(index)"); lock.unlock()
                    return
                }
                let text = json["result"]?["content"]?[0]?["text"]?.string ?? ""
                guard json["id"]?.int == index, text.contains("\"value\":\(index)") else {
                    lock.lock(); failures.append("mismatch for \(index): \(json.serialized())"); lock.unlock()
                    return
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
        XCTAssertGreaterThanOrEqual(server.diagnostics.completedRequests, 8)
    }
}

final class BridgeSupportTests: XCTestCase {
    func testEndpointValidationRequiresLoopbackAndToken() {
        let good = Data(#"{"url":"http://127.0.0.1:47821/mcp","token":"0123456789abcdef0123456789abcdef"}"#.utf8)
        XCTAssertNotNil(BridgeSupport.endpoint(from: good))
        let remote = Data(#"{"url":"http://example.com/mcp","token":"0123456789abcdef0123456789abcdef"}"#.utf8)
        XCTAssertNil(BridgeSupport.endpoint(from: remote))
        let short = Data(#"{"url":"http://127.0.0.1:47821/mcp","token":"short"}"#.utf8)
        XCTAssertNil(BridgeSupport.endpoint(from: short))
    }

    func testAgentScopeIsCooperativeAndCaseNormalised() {
        XCTAssertEqual(AgentScope.normalize(" Codex "), "codex")
        XCTAssertEqual(AgentScope.normalize(""), "external")
        XCTAssertTrue(AgentScope.canAccess(taskOrigin: "codex", agent: " Codex "))
        XCTAssertFalse(AgentScope.canAccess(taskOrigin: "codex", agent: "claude"))
        XCTAssertFalse(AgentScope.canAccess(taskOrigin: nil, agent: "codex"), "user tasks are not in any agent's scope")
    }

    func testResponseConversionNeverEmitsInvalidJSONRPC() {
        let id: JSONValue = "a"
        let valid = Data(#"{"jsonrpc":"2.0","id":"a","result":{"ok":true}}"#.utf8)
        let converted = BridgeSupport.response(for: id, post: .response(status: 200, body: valid))
        XCTAssertEqual(converted?["result"]?["ok"]?.bool, true)

        let wrongID = Data(#"{"jsonrpc":"2.0","id":"b","result":{}}"#.utf8)
        let mismatch = BridgeSupport.response(for: id, post: .response(status: 200, body: wrongID))
        XCTAssertEqual(mismatch?["id"]?.string, "a")
        XCTAssertEqual(mismatch?["error"]?["code"]?.int, -32002)

        let garbage = BridgeSupport.response(for: id, post: .response(status: 200, body: Data("<html>".utf8)))
        XCTAssertEqual(garbage?["jsonrpc"]?.string, "2.0")
        XCTAssertEqual(garbage?["error"]?["code"]?.int, -32002)

        let unauthorized = BridgeSupport.response(for: id, post: .response(status: 401, body: Data()))
        XCTAssertEqual(unauthorized?["error"]?["code"]?.int, -32001)

        let serverError = BridgeSupport.response(for: id, post: .response(status: 500, body: Data()))
        XCTAssertEqual(serverError?["error"]?["code"]?.int, -32002)

        let offline = BridgeSupport.response(for: id, post: .failure("Connection refused"))
        XCTAssertEqual(offline?["error"]?["code"]?.int, -32000)
        XCTAssertEqual(offline?["id"]?.string, "a")
    }
}
