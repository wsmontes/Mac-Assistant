import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Read-only DOM/outline evidence from the browser tab the task is explicitly operating.
/// Page content is untrusted data. This bridge never navigates, clicks, types, evaluates mutating
/// JavaScript, or reads a tab that does not uniquely match the task's own target.
public enum PerceptionDOMStatus: String, Codable, Equatable, Sendable {
    case none
    case pending
    case ready
    case unavailable
    case failed
}

public struct PerceptionDOMRequest: Equatable, Sendable {
    public var taskID: String
    public var target: PerceptionTarget
    public var generation: Int
    public var revision: Int
    public var maxCharacters: Int
    public var timeoutSeconds: Double

    public init(taskID: String, target: PerceptionTarget, generation: Int, revision: Int,
                maxCharacters: Int, timeoutSeconds: Double) {
        self.taskID = taskID
        self.target = target
        self.generation = generation
        self.revision = revision
        self.maxCharacters = max(100, min(12_000, maxCharacters))
        self.timeoutSeconds = max(0.1, min(10, timeoutSeconds))
    }
}

public struct PerceptionDOMEvidence: Equatable, Sendable {
    public var capturedAt: Date
    public var pageTitle: String?
    public var url: String?
    public var text: String
    public var outline: String
    public var elementCount: Int
    public var source: String

    public init(capturedAt: Date, pageTitle: String? = nil, url: String? = nil, text: String,
                outline: String, elementCount: Int, source: String = "omp_browser_relay") {
        self.capturedAt = capturedAt
        self.pageTitle = pageTitle
        self.url = url
        self.text = text
        self.outline = outline
        self.elementCount = elementCount
        self.source = source
    }
}

public protocol PerceptionDOMProbing: Sendable {
    /// Reads one uniquely matched tab for this task/target. Throws instead of guessing when ambiguous.
    func read(_ request: PerceptionDOMRequest) async throws -> PerceptionDOMEvidence
}

public struct NoopPerceptionDOMProbe: PerceptionDOMProbing {
    public init() {}
    public func read(_ request: PerceptionDOMRequest) async throws -> PerceptionDOMEvidence {
        throw PerceptionDOMError.unavailable("Browser DOM bridge is not configured.")
    }
}

public enum PerceptionDOMError: LocalizedError, Equatable, Sendable {
    case unavailable(String)
    case unsupportedApp(String)
    case targetNotFound(String)
    case ambiguousTab(Int)
    case timeout(TimeInterval)
    case invalidRelay(String)
    case protocolError(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let detail):
            return "Browser DOM bridge unavailable: \(detail)"
        case .unsupportedApp(let app):
            return "Browser DOM bridge does not support target app \(app); using OCR/AX evidence."
        case .targetNotFound(let detail):
            return "No uniquely targeted browser tab for DOM evidence: \(detail)"
        case .ambiguousTab(let count):
            return "Refusing DOM evidence: \(count) browser tabs match the target; pass a unique window/tab title to avoid reading a personal or ambiguous tab."
        case .timeout(let seconds):
            return "Browser DOM probe timed out after \(Int(seconds))s."
        case .invalidRelay(let detail):
            return "Invalid omp browser relay response: \(detail)"
        case .protocolError(let detail):
            return "Browser DOM protocol error: \(detail)"
        }
    }
}

public enum PerceptionBrowserTarget {
    private static let browserAppNames: Set<String> = [
        "google chrome", "google chrome canary", "google chrome beta", "chrome", "chromium", "helium",
        "microsoft edge", "edge", "brave browser", "brave", "arc", "opera", "vivaldi", "safari",
        "firefox", "mozilla firefox", "browser", "navegador",
    ]
    private static let chromiumNames: [String] = [
        "google chrome", "chrome", "chromium", "helium", "microsoft edge", "edge", "brave browser",
        "brave", "arc", "opera", "vivaldi", "edg", "headlesschrome",
    ]

    static func normalizedName(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).joined(separator: " ")
    }

    public static func isBrowserApp(_ app: String) -> Bool {
        let name = normalizedName(app)
        guard !name.isEmpty else { return false }
        if browserAppNames.contains(name) { return true }
        return ["google chrome", "microsoft edge", "brave browser", "mozilla firefox"].contains { name.hasPrefix($0 + " ") }
    }

    static func isChromiumFamily(_ text: String) -> Bool {
        let name = normalizedName(text)
        guard !name.isEmpty else { return false }
        return chromiumNames.contains { name == $0 || name.hasPrefix($0 + " ") }
    }
}

public struct PerceptionRelayEndpoint: Equatable, Sendable {
    public var url: URL
    public var port: Int
    public var pid: Int
    public var browser: String
    public var relayVersion: String
    public var webSocketURL: URL?

    public init(url: URL, port: Int, pid: Int, browser: String, relayVersion: String, webSocketURL: URL?) {
        self.url = url
        self.port = port
        self.pid = pid
        self.browser = browser
        self.relayVersion = relayVersion
        self.webSocketURL = webSocketURL
    }
}

public struct PerceptionRelayPage: Equatable, Sendable {
    public var id: String
    public var title: String
    public var url: String

    public init(id: String, title: String, url: String) {
        self.id = id
        self.title = title
        self.url = url
    }
}

public struct PerceptionRelayListing: Equatable, Sendable {
    public var endpoint: PerceptionRelayEndpoint
    public var pages: [PerceptionRelayPage]

    public init(endpoint: PerceptionRelayEndpoint, pages: [PerceptionRelayPage]) {
        self.endpoint = endpoint
        self.pages = pages
    }
}

public enum PerceptionBrowserTabSelection: Equatable, Sendable {
    case selected(relay: PerceptionRelayEndpoint, page: PerceptionRelayPage)
    case notFound
    case ambiguous(Int)
    case unsupportedApp
}

/// Mirrors the conservative window policy for tabs: only Chromium-family relays are considered for a
/// Chromium-family app, and a tab is read only when exactly one page matches the task target.
public enum PerceptionBrowserTabSelector {
    public static func choose(listings: [PerceptionRelayListing], target: PerceptionTarget) -> PerceptionBrowserTabSelection {
        guard PerceptionBrowserTarget.isChromiumFamily(target.app) else { return .unsupportedApp }
        let compatible = listings.filter { PerceptionBrowserTarget.isChromiumFamily($0.endpoint.browser) }
        let title = target.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let url = target.url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var candidates: [(PerceptionRelayEndpoint, PerceptionRelayPage)] = []
        for listing in compatible {
            for page in listing.pages {
                if !title.isEmpty && !titlesMatch(page.title, title) { continue }
                if !url.isEmpty && !urlsMatch(page.url, url) { continue }
                candidates.append((listing.endpoint, page))
            }
        }
        guard !candidates.isEmpty else { return .notFound }
        if candidates.count > 1 { return .ambiguous(candidates.count) }
        return .selected(relay: candidates[0].0, page: candidates[0].1)
    }

    static func titlesMatch(_ tabTitle: String, _ windowTitle: String) -> Bool {
        let tab = tabTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let win = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !tab.isEmpty, !win.isEmpty else { return false }
        return tab == win || win.hasPrefix(tab) || tab.hasPrefix(win)
    }

    static func urlsMatch(_ pageURL: String, _ targetURL: String) -> Bool {
        guard let lhs = normalizedURL(pageURL), let rhs = normalizedURL(targetURL) else { return false }
        return lhs == rhs
    }

    private static func normalizedURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else { return nil }
        components.fragment = nil
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        var path = components.path
        if path.isEmpty { path = "/" }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        components.path = path
        return components.string
    }
}

/// Builds a compact, bounded outline from the same CDP accessibility tree omp-cua uses for browser pages.
public struct PerceptionCDPOutlineResult: Equatable, Sendable {
    public var outline: String
    public var elementCount: Int

    public init(outline: String, elementCount: Int) {
        self.outline = outline
        self.elementCount = elementCount
    }
}

public enum PerceptionCDPOutlineBuilder {
    private static let transparentRoles: Set<String> = [
        "none", "generic", "presentation", "ignored", "genericcontainer",
    ]
    private static let redundantRoles: Set<String> = ["inlinetextbox", "linebreak"]
    private static let maxNameCharacters = 400

    public static func build(nodes: [JSONValue], maxCharacters: Int) -> PerceptionCDPOutlineResult {
        let limit = max(100, min(12_000, maxCharacters))
        var records: [String: JSONValue] = [:]
        var order: [String] = []
        for (index, node) in nodes.enumerated() {
            let id = identifier(node["nodeId"]) ?? "node-\(index)"
            if records[id] == nil {
                records[id] = node
                order.append(id)
            }
        }
        let roots = order.filter { id in
            guard let parent = identifier(records[id]?["parentId"]) else { return true }
            return records[parent] == nil
        }

        var lines: [String] = []
        var characters = 0
        var count = 0
        var seen = Set<String>()

        func appendLine(_ line: String, depth: Int) {
            guard characters < limit else { return }
            let indent = String(repeating: "  ", count: max(0, min(depth, 12)))
            var text = indent + line
            if characters + text.count > limit {
                text = String(text.prefix(max(0, limit - characters)))
            }
            guard !text.isEmpty else { return }
            lines.append(text)
            characters += text.count + 1
            count += 1
        }

        func visit(_ id: String, depth: Int, parentName: String) {
            guard !seen.contains(id), let node = records[id] else { return }
            seen.insert(id)
            let role = axString(node["role"]).lowercased()
            let rawName = clip(axString(node["name"]))
            let childIDs = (node["childIds"]?.array ?? []).compactMap { identifier($0) }.filter { records[$0] != nil }

            if redundantRoles.contains(role) { return }
            if role == "statictext" && (rawName.isEmpty || rawName == parentName) {
                for child in childIDs { visit(child, depth: depth, parentName: parentName) }
                return
            }
            let ignored = node["ignored"]?.bool ?? false
            if ignored || transparentRoles.contains(role) {
                for child in childIDs { visit(child, depth: depth, parentName: parentName) }
                return
            }

            let value = hasProtectedValue(node, role: role) ? "" : clip(axString(node["value"]))
            let structural = role == "document" || role == "webarea" || role == "rootwebarea"
            if !rawName.isEmpty || !value.isEmpty || structural {
                var line = role.isEmpty ? "node" : role
                if !rawName.isEmpty { line += " \"\(escape(rawName))\"" }
                if !value.isEmpty { line += " value=\"\(escape(value))\"" }
                appendLine(line, depth: depth)
            }
            for child in childIDs {
                visit(child, depth: depth + 1, parentName: rawName.isEmpty ? parentName : rawName)
            }
        }

        for root in roots { visit(root, depth: 0, parentName: "") }
        return PerceptionCDPOutlineResult(outline: lines.joined(separator: "\n"), elementCount: count)
    }

    private static func identifier(_ raw: JSONValue?) -> String? {
        if let string = raw?.string, !string.isEmpty { return string }
        if let integer = raw?.int { return String(integer) }
        return nil
    }

    private static func axString(_ raw: JSONValue?) -> String {
        if let value = raw?["value"]?.string { return value.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let value = raw?.string { return value.trimmingCharacters(in: .whitespacesAndNewlines) }
        return ""
    }

    private static func clip(_ text: String) -> String {
        guard text.count > maxNameCharacters else { return text }
        return String(text.prefix(maxNameCharacters)) + "…"
    }

    private static func hasProtectedValue(_ node: JSONValue, role: String) -> Bool {
        let lowered = role.lowercased()
        if lowered.contains("password") || lowered.contains("secure") { return true }
        for property in node["properties"]?.array ?? [] {
            guard property["name"]?.string?.lowercased() == "protected" else { continue }
            if property["value"]?["value"]?.bool == true || property["value"]?.bool == true { return true }
        }
        return false
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// Read-only client for the existing local omp browser relay (the same relay omp-cua's `browser_attach`
/// uses). Discovery mirrors `relay-discovery.ts`: live `<pid>-<port>` records under
/// `~/.omp/browser-relay/endpoints`, validated by `/json/version` carrying `ompRelayVersion`.
public struct OMPBrowserRelayDOMProbe: PerceptionDOMProbing {
    private let endpointsDirectory: URL
    private let http: any PerceptionHTTPTransport
    private let now: @Sendable () -> Date

    public init(endpointsDirectory: URL? = nil,
                http: any PerceptionHTTPTransport = URLSessionPerceptionTransport(),
                now: @escaping @Sendable () -> Date = Date.init) {
        self.endpointsDirectory = endpointsDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".omp/browser-relay/endpoints")
        self.http = http
        self.now = now
    }

    public func read(_ request: PerceptionDOMRequest) async throws -> PerceptionDOMEvidence {
        try Task.checkCancellation()
        guard PerceptionBrowserTarget.isChromiumFamily(request.target.app) else {
            throw PerceptionDOMError.unsupportedApp(request.target.app)
        }
        let timeout = request.timeoutSeconds
        let endpoints = await discoverRelays(timeout: min(1, timeout))
        try Task.checkCancellation()
        guard !endpoints.isEmpty else {
            throw PerceptionDOMError.unavailable("No live omp browser relay was found; OCR/AX fallback stays active.")
        }

        var listings: [PerceptionRelayListing] = []
        for endpoint in endpoints {
            try Task.checkCancellation()
            guard let listURL = URL(string: endpoint.url.absoluteString + "/json/list"),
                  let json = try? await fetchJSON(listURL, timeout: timeout) else { continue }
            listings.append(PerceptionRelayListing(endpoint: endpoint, pages: parsePages(json)))
        }
        guard !listings.isEmpty else {
            throw PerceptionDOMError.unavailable("The omp browser relay did not answer /json/list.")
        }

        let selection = PerceptionBrowserTabSelector.choose(listings: listings, target: request.target)
        let relay: PerceptionRelayEndpoint
        let page: PerceptionRelayPage
        switch selection {
        case .selected(let selectedRelay, let selectedPage):
            relay = selectedRelay
            page = selectedPage
        case .notFound:
            throw PerceptionDOMError.targetNotFound("\(request.target.app) \(request.target.windowTitle ?? "(no title)")")
        case .ambiguous(let count):
            throw PerceptionDOMError.ambiguousTab(count)
        case .unsupportedApp:
            throw PerceptionDOMError.unsupportedApp(request.target.app)
        }
        guard let webSocketURL = relay.webSocketURL else {
            throw PerceptionDOMError.invalidRelay("loopback webSocketDebuggerUrl missing")
        }

        let socket = RelayWebSocketClient(url: webSocketURL, timeout: timeout)
        socket.open()
        do {
            let attach = try await socket.request(method: "Target.attachToTarget",
                                                  params: ["targetId": .string(page.id), "flatten": .bool(true)])
            guard let sessionID = attach["sessionId"]?.string, !sessionID.isEmpty else {
                throw PerceptionDOMError.protocolError("Target.attachToTarget returned no sessionId")
            }
            do {
                let limit = request.maxCharacters
                let expression = """
                (() => {
                  const text = document.body && typeof document.body.innerText === "string" ? document.body.innerText : "";
                  return JSON.stringify({
                    title: document.title || "",
                    url: location.href || "",
                    text: text.slice(0, \(limit))
                  });
                })()
                """
                let evaluated = try await socket.request(method: "Runtime.evaluate",
                                                         params: ["expression": .string(expression),
                                                                  "returnByValue": .bool(true)],
                                                         sessionId: sessionID)
                if let details = evaluated["exceptionDetails"] {
                    let message = details["exception"]?["description"]?.string ?? details["text"]?.string ?? "evaluation failed"
                    throw PerceptionDOMError.protocolError(message)
                }
                guard let rawValue = evaluated["result"]?["value"]?.string,
                      let pageData = decodePageData(rawValue) else {
                    throw PerceptionDOMError.protocolError("Runtime.evaluate returned no page data")
                }
                let ax = try await socket.request(method: "Accessibility.getFullAXTree", params: [:], sessionId: sessionID)
                let outline = PerceptionCDPOutlineBuilder.build(nodes: ax["nodes"]?.array ?? [], maxCharacters: limit)
                let text = String((pageData.text ?? "").prefix(limit))
                let title = (pageData.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? pageData.title : page.title
                let url = (pageData.url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? pageData.url : page.url
                _ = try? await socket.request(method: "Target.detachFromTarget",
                                              params: ["sessionId": .string(sessionID)])
                socket.close()
                return PerceptionDOMEvidence(capturedAt: now(), pageTitle: title, url: url, text: text,
                                             outline: outline.outline, elementCount: outline.elementCount,
                                             source: "omp_browser_relay")
            } catch {
                _ = try? await socket.request(method: "Target.detachFromTarget",
                                              params: ["sessionId": .string(sessionID)])
                socket.close()
                throw error
            }
        } catch {
            socket.close()
            if error is PerceptionDOMError || error is CancellationError { throw error }
            throw PerceptionDOMError.protocolError(error.localizedDescription)
        }
    }

    private struct PageData: Codable {
        var title: String?
        var url: String?
        var text: String?
    }

    private func decodePageData(_ raw: String) -> PageData? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PageData.self, from: data)
    }

    private func parsePages(_ json: JSONValue) -> [PerceptionRelayPage] {
        (json.array ?? []).compactMap { entry in
            guard entry["type"]?.string == "page",
                  let id = entry["id"]?.string, !id.isEmpty else { return nil }
            return PerceptionRelayPage(id: id, title: entry["title"]?.string ?? "", url: entry["url"]?.string ?? "")
        }
    }

    private func discoverRelays(timeout: TimeInterval) async -> [PerceptionRelayEndpoint] {
        var found: [PerceptionRelayEndpoint] = []
        for record in endpointRecords().prefix(8) {
            guard let base = URL(string: "http://127.0.0.1:\(record.port)"),
                  let versionURL = URL(string: base.absoluteString + "/json/version"),
                  let version = try? await fetchJSON(versionURL, timeout: timeout),
                  let relayVersion = version["ompRelayVersion"]?.string else { continue }
            let browser = version["Browser"]?.string ?? "unknown"
            var wsURL: URL?
            if let raw = version["webSocketDebuggerUrl"]?.string,
               let candidate = URL(string: raw),
               isLoopbackWebSocket(candidate, expectedPort: record.port) {
                wsURL = candidate
            }
            found.append(PerceptionRelayEndpoint(url: base, port: record.port, pid: record.pid,
                                                 browser: browser, relayVersion: relayVersion,
                                                 webSocketURL: wsURL))
        }
        return found
    }

    private struct EndpointRecord {
        var pid: Int
        var port: Int
        var started: Date
    }

    private func endpointRecords() -> [EndpointRecord] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: endpointsDirectory.path) else { return [] }
        var records: [EndpointRecord] = []
        for name in names {
            let parts = name.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let pid = Int(parts[0]), let port = Int(parts[1]),
                  pid > 0, (1...65535).contains(port),
                  Self.isProcessAlive(pid) else { continue }
            let path = endpointsDirectory.appendingPathComponent(name).path
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            let started = (attributes?[.modificationDate] as? Date) ?? Date.distantPast
            records.append(EndpointRecord(pid: pid, port: port, started: started))
        }
        return records.sorted { $0.started > $1.started }
    }

    private static func isProcessAlive(_ pid: Int) -> Bool {
        #if canImport(Darwin)
        if kill(pid_t(pid), 0) == 0 { return true }
        return errno == EPERM
        #else
        return true
        #endif
    }

    private func isLoopbackWebSocket(_ url: URL, expectedPort: Int) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "ws" else { return false }
        guard let host = url.host?.lowercased(), ["127.0.0.1", "localhost", "::1"].contains(host) else { return false }
        return url.port == expectedPort
    }

    private func fetchJSON(_ url: URL, timeout: TimeInterval) async throws -> JSONValue {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = max(0.1, timeout)
        let http = self.http
        let bounded = max(0.1, timeout)
        let (data, response) = try await withThrowingTaskGroup(of: (Data, HTTPURLResponse).self) { group in
            group.addTask {
                try await http.send(request)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(bounded * 1_000_000_000))
                throw PerceptionDOMError.timeout(bounded)
            }
            do {
                guard let first = try await group.next() else {
                    throw PerceptionDOMError.protocolError("HTTP transport returned no response")
                }
                group.cancelAll()
                return first
            } catch {
                group.cancelAll()
                throw error
            }
        }
        guard (200..<300).contains(response.statusCode) else {
            throw PerceptionDOMError.protocolError("relay HTTP \(response.statusCode)")
        }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}

private final class RelayWebSocketClient: @unchecked Sendable {
    private let timeout: TimeInterval
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private var nextID = 1

    init(url: URL, timeout: TimeInterval) {
        self.timeout = max(0.1, timeout)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = max(0.5, timeout)
        configuration.timeoutIntervalForResource = max(1, timeout)
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        self.session = session
        self.task = session.webSocketTask(with: url)
    }

    func open() {
        task.resume()
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func request(method: String, params: [String: JSONValue], sessionId: String? = nil) async throws -> JSONValue {
        let id = nextID
        nextID += 1
        var payload: [String: JSONValue] = [
            "id": .number(Double(id)),
            "method": .string(method),
            "params": .object(params),
        ]
        if let sessionId { payload["sessionId"] = .string(sessionId) }
        try await sendWithTimeout(JSONValue.object(payload).serialized())
        while true {
            let message = try await receiveWithTimeout()
            let data: Data
            switch message {
            case .string(let text): data = Data(text.utf8)
            case .data(let raw): data = raw
            @unknown default: continue
            }
            guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            guard decoded["id"]?.int == id else { continue }
            if let error = decoded["error"] {
                throw PerceptionDOMError.protocolError(error["message"]?.string ?? "CDP command failed")
            }
            return decoded["result"] ?? .null
        }
    }

    private func sendWithTimeout(_ text: String) async throws {
        let task = self.task
        let timeout = self.timeout
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await task.send(.string(text))
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                task.cancel(with: .goingAway, reason: nil)
                throw PerceptionDOMError.timeout(timeout)
            }
            do {
                _ = try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                task.cancel(with: .goingAway, reason: nil)
                throw error
            }
        }
    }

    private func receiveWithTimeout() async throws -> URLSessionWebSocketTask.Message {
        let task = self.task
        let timeout = self.timeout
        return try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask {
                try await task.receive()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                task.cancel(with: .goingAway, reason: nil)
                throw PerceptionDOMError.timeout(timeout)
            }
            do {
                guard let message = try await group.next() else {
                    throw PerceptionDOMError.protocolError("WebSocket receive produced no message")
                }
                group.cancelAll()
                return message
            } catch {
                group.cancelAll()
                task.cancel(with: .goingAway, reason: nil)
                throw error
            }
        }
    }
}
