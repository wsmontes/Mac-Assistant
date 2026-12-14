import Foundation
import AssistantCore

/// `assistant-mcp --bridge`: a stdio MCP server that forwards everything to the running Mac Assistant app.
/// Codex and Claude Code start it like any other MCP server. It finds the app through `bridge.json`, and opens the app if it is not running.
enum BridgeProxy {
    private struct Endpoint { var url: URL; var token: String }

    private static var infoFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/bridge.json")
    }

    private static func endpoint() -> Endpoint? {
        guard let data = try? Data(contentsOf: infoFile), let info = try? JSONDecoder().decode(JSONValue.self, from: data),
              let url = info["url"]?.string.flatMap(URL.init(string:)), let token = info["token"]?.string else { return nil }
        return Endpoint(url: url, token: token)
    }

    private static func post(_ line: String, to endpoint: Endpoint, timeout: TimeInterval) -> (status: Int, body: Data)? {
        var request = URLRequest(url: endpoint.url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(line.utf8)
        nonisolated(unsafe) var result: (Int, Data)?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse { result = (http.statusCode, data ?? Data()) }
            done.signal()
        }.resume()
        done.wait()
        return result
    }

    /// Starts the app if needed and waits for it to publish where it listens.
    private static func reachable(probe: String) -> Endpoint? {
        if let endpoint = endpoint(), post(probe, to: endpoint, timeout: 3) != nil { return endpoint }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-g", "-b", "com.wsmontes.mac-assistant"]
        try? open.run(); open.waitUntilExit()
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval: 0.5)
            if let endpoint = endpoint(), post(probe, to: endpoint, timeout: 3) != nil { return endpoint }
        }
        return nil
    }

    static func run() -> Never {
        let ping = #"{"jsonrpc":"2.0","id":0,"method":"ping"}"#
        var current: Endpoint?
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty, let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { continue }
            let id = message["id"]
            if current == nil { current = reachable(probe: ping) }
            guard let endpoint = current, let (status, body) = post(line, to: endpoint, timeout: 650) else {
                current = nil
                if let id {
                    emit(["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": "Mac Assistant is not running and could not be started. Open it and try again."]])
                }
                continue
            }
            if status == 401 { current = nil }
            if id != nil, !body.isEmpty { FileHandle.standardOutput.write(body + Data("\n".utf8)) }
        }
        exit(0)
    }

    private static func emit(_ message: JSONValue) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }
}
