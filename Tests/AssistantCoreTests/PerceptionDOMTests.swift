import XCTest
import Network
@testable import AssistantCore

// MARK: - Fakes

private final class DOMFakeCapturer: PerceptionCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var _startCount = 0
    private var _stopCount = 0
    private var _evidence: PerceptionEvidence?
    private var sampleHandler: (@Sendable (PerceptionSample) -> Void)?
    var startFailure: PerceptionCaptureFailure?

    var startCount: Int { lock.lock(); defer { lock.unlock() }; return _startCount }
    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return _stopCount }
    var evidence: PerceptionEvidence? {
        get { lock.lock(); defer { lock.unlock() }; return _evidence }
        set { lock.lock(); _evidence = newValue; lock.unlock() }
    }

    func start(target: PerceptionTarget, intervalMilliseconds: Int,
               onSample: @escaping @Sendable (PerceptionSample) -> Void,
               onError: @escaping @Sendable (PerceptionCaptureFailure) -> Void) async -> PerceptionCaptureFailure? {
        lock.lock()
        _startCount += 1
        sampleHandler = onSample
        let failure = startFailure
        lock.unlock()
        return failure
    }

    func stop() async {
        lock.lock(); _stopCount += 1; lock.unlock()
    }

    func latestEvidence() async -> PerceptionEvidence? {
        lock.lock(); defer { lock.unlock() }; return _evidence
    }

    func emit(_ sample: PerceptionSample) {
        lock.lock(); let handler = sampleHandler; lock.unlock()
        handler?(sample)
    }
}

private final class DOMCapturerRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [DOMFakeCapturer] = []
    private var ids: [String] = []
    var startFailure: PerceptionCaptureFailure?

    func make(_ taskID: String) -> DOMFakeCapturer {
        let capturer = DOMFakeCapturer()
        lock.lock(); capturer.startFailure = startFailure; list.append(capturer); ids.append(taskID); lock.unlock()
        return capturer
    }

    func last(for taskID: String) -> DOMFakeCapturer? {
        lock.lock(); defer { lock.unlock() }
        guard let index = ids.lastIndex(of: taskID) else { return nil }
        return list[index]
    }
}

private final class DOMFakeOCR: PerceptionOCR, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var text: String
    var delay: TimeInterval

    init(text: String = "OCR fallback", delay: TimeInterval = 0) {
        self.text = text
        self.delay = delay
    }

    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }

    func recognize(imageData: Data) async throws -> PerceptionOCRResult {
        lock.lock(); _calls += 1; let delay = delay; let text = text; lock.unlock()
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        return PerceptionOCRResult(text: text, confidence: 0.9)
    }
}

private final class DOMFakeVision: UITarsInferring, @unchecked Sendable {
    private let lock = NSLock()
    private var _inferCalls = 0
    private var _probeCalls = 0
    private var _ensureCalls = 0
    private var _cancelled = 0
    var delay: TimeInterval = 0
    var loaded: Bool

    init(loaded: Bool = true) { self.loaded = loaded }

    var inferCalls: Int { lock.lock(); defer { lock.unlock() }; return _inferCalls }
    var probeCalls: Int { lock.lock(); defer { lock.unlock() }; return _probeCalls }
    var ensureCalls: Int { lock.lock(); defer { lock.unlock() }; return _ensureCalls }
    var cancelledCalls: Int { lock.lock(); defer { lock.unlock() }; return _cancelled }

    private func status() -> PerceptionModelStatus {
        PerceptionModelStatus(model: "ui-tars-1.5-7b", endpoint: "http://127.0.0.1:1234/v1",
                              serverReachable: true, available: true, loaded: loaded,
                              loadedModels: loaded ? ["ui-tars-1.5-7b"] : [],
                              state: loaded ? "loaded" : "notLoaded")
    }

    func probe(configuration: PerceptionConfiguration) async -> PerceptionModelStatus {
        lock.lock(); _probeCalls += 1; lock.unlock()
        return status()
    }

    func ensureLoaded(configuration: PerceptionConfiguration) async -> PerceptionModelStatus {
        lock.lock(); _ensureCalls += 1; lock.unlock()
        return status()
    }

    func infer(imageData: Data, imageWidth: Int, imageHeight: Int, objective: String, context: String?,
               configuration: PerceptionConfiguration) async throws -> UITarsInferenceResult {
        lock.lock(); _inferCalls += 1; let delay = self.delay; lock.unlock()
        if delay > 0 {
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                lock.lock(); _cancelled += 1; lock.unlock()
                throw CancellationError()
            }
        }
        let suggestion = UITarsActionParser.parse("Thought: Click.\nAction: click(start_box='<|box_start|>(10,10)<|box_end|>')",
                                                  imageWidth: imageWidth, imageHeight: imageHeight)
        return UITarsInferenceResult(raw: suggestion.raw, suggestion: suggestion,
                                     model: configuration.model, latencyMs: Int(delay * 1000))
    }

    func unloadOwnedIfSafe(configuration: PerceptionConfiguration, activeScopes: Int) async {}
}

private final class DOMFakeProbe: PerceptionDOMProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [PerceptionDOMRequest] = []
    private let handler: @Sendable (PerceptionDOMRequest) async throws -> PerceptionDOMEvidence

    init(handler: @escaping @Sendable (PerceptionDOMRequest) async throws -> PerceptionDOMEvidence) {
        self.handler = handler
    }

    var requests: [PerceptionDOMRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
    var count: Int { lock.lock(); defer { lock.unlock() }; return _requests.count }

    func read(_ request: PerceptionDOMRequest) async throws -> PerceptionDOMEvidence {
        lock.lock(); _requests.append(request); lock.unlock()
        return try await handler(request)
    }
}

private final class DOMFakeHTTPTransport: PerceptionHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _paths: [String] = []
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    var paths: [String] { lock.lock(); defer { lock.unlock() }; return _paths }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock(); _paths.append(request.url?.path ?? ""); lock.unlock()
        return try await handler(request)
    }
}

// MARK: - Helpers

private let domSyntheticPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y9Z0xQAAAAASUVORK5CYII=")!
private let domEvidence = PerceptionEvidence(capturedAt: Date(), width: 800, height: 600,
                                             imageData: domSyntheticPNG, axText: "AX: Inbox",
                                             pageTitle: "AX Title", url: "https://ax.example.test/")

private func domTempStore() -> PerceptionStateStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("perception-dom-tests-\(UUID().uuidString)")
    return PerceptionStateStore(file: directory.appendingPathComponent("state.json"))
}

private func domConfig(domEnabled: Bool = true, debounceMilliseconds: Int = 0,
                       minIntervalMilliseconds: Int = 0, maxText: Int = 1000) -> PerceptionConfiguration {
    PerceptionConfiguration(enabled: true, model: "ui-tars-1.5-7b",
                            endpoint: URL(string: "http://127.0.0.1:1234/v1")!,
                            autoLoadModel: false, unloadOwnedAfterSeconds: 0,
                            inferenceTimeoutSeconds: 5, debounceMilliseconds: debounceMilliseconds,
                            minIntervalMilliseconds: minIntervalMilliseconds,
                            maxObservationAgeSeconds: 30, idleTimeoutSeconds: 60, maxScopes: 2,
                            maxTextCharacters: maxText, contextTokens: 1024,
                            captureIntervalMilliseconds: 500, minAvailableMemoryGB: 5,
                            defaultBrowserApp: "Google Chrome",
                            browserDOMEnabled: domEnabled, browserDOMTimeoutSeconds: 1)
}

private func domEngine(config: PerceptionConfiguration, store: PerceptionStateStore,
                       registry: DOMCapturerRegistry, ocr: DOMFakeOCR = DOMFakeOCR(),
                       vision: DOMFakeVision = DOMFakeVision(), probe: DOMFakeProbe) -> PerceptionEngine {
    PerceptionEngine(dependencies: PerceptionEngine.Dependencies(
        store: store,
        configuration: { config },
        capturerFactory: { taskID in registry.make(taskID) },
        ocr: ocr,
        vision: vision,
        dom: probe
    ))
}

private func domWaitFor(_ timeout: TimeInterval = 4, _ condition: @escaping @Sendable () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private func domAssertEventually(_ timeout: TimeInterval = 4, file: StaticString = #filePath, line: UInt = #line,
                                 _ condition: @escaping @Sendable () -> Bool) async {
    let satisfied = await domWaitFor(timeout, condition)
    XCTAssertTrue(satisfied, file: file, line: line)
}

private func relayEndpoint(port: Int = 50000, pid: Int = 1, browser: String = "Chrome/159.0.0.0") -> PerceptionRelayEndpoint {
    PerceptionRelayEndpoint(url: URL(string: "http://127.0.0.1:\(port)")!, port: port, pid: pid,
                            browser: browser, relayVersion: "1.0",
                            webSocketURL: URL(string: "ws://127.0.0.1:\(port)/devtools/browser/test"))
}

// MARK: - Pure DOM/relay tests

final class PerceptionBrowserDOMTests: XCTestCase {
    func testTabSelectorRefusesPersonalOrAmbiguousTabsAndUnsupportedBrowsers() {
        let relay = relayEndpoint()
        let pages = [
            PerceptionRelayPage(id: "work", title: "Inbox - Work", url: "https://mail.example.test/inbox"),
            PerceptionRelayPage(id: "personal", title: "Inbox - Personal", url: "https://bank.example.test/inbox"),
            PerceptionRelayPage(id: "docs", title: "Docs", url: "https://docs.example.test/"),
        ]
        let listing = PerceptionRelayListing(endpoint: relay, pages: pages)

        // Ambiguous title matches two tabs: refuse instead of picking one.
        let ambiguous = PerceptionBrowserTabSelector.choose(
            listings: [listing],
            target: PerceptionTarget(app: "Google Chrome", windowTitle: "Inbox"))
        guard case .ambiguous(let count) = ambiguous else {
            return XCTFail("expected ambiguous, got \(ambiguous)")
        }
        XCTAssertEqual(count, 2)

        // The same title with an explicit URL narrows to one tab.
        let narrowed = PerceptionBrowserTabSelector.choose(
            listings: [listing],
            target: PerceptionTarget(app: "Google Chrome", windowTitle: "Inbox", url: "https://mail.example.test/inbox/"))
        guard case .selected(_, let work) = narrowed else {
            return XCTFail("expected selected, got \(narrowed)")
        }
        XCTAssertEqual(work.id, "work")

        // No title/url with several tabs is ambiguous; one tab is safe.
        let untargeted = PerceptionBrowserTabSelector.choose(
            listings: [listing], target: PerceptionTarget(app: "Google Chrome"))
        guard case .ambiguous(let untargetedCount) = untargeted else {
            return XCTFail("expected ambiguous, got \(untargeted)")
        }
        XCTAssertEqual(untargetedCount, 3)
        let single = PerceptionBrowserTabSelector.choose(
            listings: [PerceptionRelayListing(endpoint: relay, pages: [pages[0]])],
            target: PerceptionTarget(app: "Google Chrome"))
        guard case .selected(_, let only) = single else {
            return XCTFail("expected selected, got \(single)")
        }
        XCTAssertEqual(only.id, "work")

        // Missing title never falls back to another tab.
        XCTAssertEqual(PerceptionBrowserTabSelector.choose(
            listings: [listing],
            target: PerceptionTarget(app: "Google Chrome", windowTitle: "Missing")), .notFound)
        XCTAssertEqual(PerceptionBrowserTabSelector.choose(
            listings: [listing],
            target: PerceptionTarget(app: "Google Chrome", windowTitle: "Docs", url: "https://wrong.example.test/")), .notFound)

        // A non-Chromium app or a non-Chromium relay is not read.
        XCTAssertEqual(PerceptionBrowserTabSelector.choose(
            listings: [listing],
            target: PerceptionTarget(app: "Safari", windowTitle: "Docs")), .unsupportedApp)
        XCTAssertEqual(PerceptionBrowserTabSelector.choose(
            listings: [PerceptionRelayListing(endpoint: relayEndpoint(browser: "Safari/17"), pages: [pages[2]])],
            target: PerceptionTarget(app: "Google Chrome", windowTitle: "Docs")), .notFound)

        // Two relays exposing the same matching title remain ambiguous.
        let second = PerceptionRelayListing(endpoint: relayEndpoint(port: 50001), pages: [pages[2]])
        let multiRelay = PerceptionBrowserTabSelector.choose(
            listings: [PerceptionRelayListing(endpoint: relay, pages: [pages[2]]), second],
            target: PerceptionTarget(app: "Google Chrome", windowTitle: "Docs"))
        guard case .ambiguous(let relayCount) = multiRelay else {
            return XCTFail("expected ambiguous across relays, got \(multiRelay)")
        }
        XCTAssertEqual(relayCount, 2)
    }

    func testCDPOutlineBuilderFlattensTransparentNodesAndProtectsValues() {
        let nodes: [JSONValue] = [
            ["nodeId": "1", "role": ["value": "WebArea"], "name": ["value": "Example"], "childIds": ["2", "3", "4", "5", "6", "8"]],
            ["nodeId": "2", "parentId": "1", "role": ["value": "heading"], "name": ["value": "Example Domain"], "childIds": ["2a"]],
            ["nodeId": "2a", "parentId": "2", "role": ["value": "StaticText"], "name": ["value": "Example Domain"]],
            ["nodeId": "3", "parentId": "1", "role": ["value": "link"], "name": ["value": "More information"]],
            ["nodeId": "4", "parentId": "1", "role": ["value": "textbox"], "name": ["value": "Email"], "value": ["value": "a@b.test"]],
            ["nodeId": "5", "parentId": "1", "role": ["value": "textbox"], "name": ["value": "Password"], "value": ["value": "hunter2"],
             "properties": [["name": "protected", "value": ["value": true]]]],
            ["nodeId": "6", "parentId": "1", "role": ["value": "generic"], "name": ["value": ""], "childIds": ["7"]],
            ["nodeId": "7", "parentId": "6", "role": ["value": "button"], "name": ["value": "Continue"]],
            ["nodeId": "8", "parentId": "1", "role": ["value": "button"], "name": ["value": "Hidden"], "ignored": true],
        ]
        let result = PerceptionCDPOutlineBuilder.build(nodes: nodes, maxCharacters: 2000)
        XCTAssertTrue(result.outline.contains("webarea \"Example\""))
        XCTAssertTrue(result.outline.contains("heading \"Example Domain\""))
        XCTAssertTrue(result.outline.contains("link \"More information\""))
        XCTAssertTrue(result.outline.contains("textbox \"Email\" value=\"a@b.test\""))
        XCTAssertTrue(result.outline.contains("textbox \"Password\""))
        XCTAssertTrue(result.outline.contains("button \"Continue\""))
        XCTAssertFalse(result.outline.contains("hunter2"), "protected fields must not expose values")
        XCTAssertFalse(result.outline.contains("Hidden"), "ignored nodes are skipped")
        XCTAssertEqual(result.outline.components(separatedBy: "Example Domain").count - 1, 1,
                       "static text repeating its parent is dropped")
        XCTAssertGreaterThanOrEqual(result.elementCount, 5)

        let bounded = PerceptionCDPOutlineBuilder.build(nodes: nodes, maxCharacters: 100)
        XCTAssertLessThanOrEqual(bounded.outline.count, 100)
    }

    func testStateDecodingBackfillsMissingDOMFields() throws {
        let target = PerceptionTarget(app: "Google Chrome", windowTitle: "Legacy")
        let snapshot = PerceptionSnapshot(taskID: "task-legacy", objective: "Old cache", target: target,
                                          generation: 1, revision: 1, captureAt: Date(), updatedAt: Date(),
                                          phase: .ready, changeDigest: "x", ocrText: "legacy OCR",
                                          visualStatus: .ready)
        let encoded = try JSONEncoder().encode(snapshot)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["domStatus", "domError", "domText", "outlineText", "domElementCount", "domCharacters",
                    "outlineCharacters", "domCapturedAt", "domSource"] {
            object.removeValue(forKey: key)
        }
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(PerceptionSnapshot.self, from: legacy)
        XCTAssertEqual(decoded.ocrText, "legacy OCR")
        XCTAssertEqual(decoded.domStatus, .none)
        XCTAssertNil(decoded.domText)
        XCTAssertEqual(decoded.domElementCount, 0)
    }

    func testRelayProbeRefusesAmbiguousAndUnavailableTargetsBeforeAttaching() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("omp-relay-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let port = 50123
        let record = directory.appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(port)")
        FileManager.default.createFile(atPath: record.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: record) }

        let transport = DOMFakeHTTPTransport { request in
            let path = request.url?.path ?? ""
            let json: String
            if path == "/json/version" {
                json = "{\"ompRelayVersion\":\"1.0\",\"Browser\":\"Chrome/159.0.0.0\",\"webSocketDebuggerUrl\":\"ws://127.0.0.1:\(port)/devtools/browser/test\"}"
            } else if path == "/json/list" {
                json = "[{\"type\":\"page\",\"id\":\"a\",\"title\":\"Inbox - Work\",\"url\":\"https://mail.example.test/inbox\"},{\"type\":\"page\",\"id\":\"b\",\"title\":\"Inbox - Personal\",\"url\":\"https://bank.example.test/inbox\"}]"
            } else {
                json = "{}"
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            return (Data(json.utf8), response)
        }
        let probe = OMPBrowserRelayDOMProbe(endpointsDirectory: directory, http: transport)
        let request = PerceptionDOMRequest(taskID: "task-1",
                                           target: PerceptionTarget(app: "Google Chrome", windowTitle: "Inbox"),
                                           generation: 1, revision: 1, maxCharacters: 1000, timeoutSeconds: 0.5)
        do {
            _ = try await probe.read(request)
            XCTFail("ambiguous tab must be refused")
        } catch let error as PerceptionDOMError {
            XCTAssertEqual(error, .ambiguousTab(2))
        }

        let missing = PerceptionDOMRequest(taskID: "task-1",
                                           target: PerceptionTarget(app: "Google Chrome", windowTitle: "Missing"),
                                           generation: 1, revision: 1, maxCharacters: 1000, timeoutSeconds: 0.5)
        do {
            _ = try await probe.read(missing)
            XCTFail("missing tab must not fall back to a personal tab")
        } catch let error as PerceptionDOMError {
            if case .targetNotFound = error {} else { XCTFail("expected targetNotFound, got \(error)") }
        }

        let safari = PerceptionDOMRequest(taskID: "task-1",
                                          target: PerceptionTarget(app: "Safari", windowTitle: "Inbox - Work"),
                                          generation: 1, revision: 1, maxCharacters: 1000, timeoutSeconds: 0.5)
        do {
            _ = try await probe.read(safari)
            XCTFail("Safari has no omp CDP relay")
        } catch let error as PerceptionDOMError {
            if case .unsupportedApp = error {} else { XCTFail("expected unsupportedApp, got \(error)") }
        }

        // A dead pid record is ignored and no HTTP call is made.
        try? FileManager.default.removeItem(at: record)
        let dead = directory.appendingPathComponent("999999-\(port)")
        FileManager.default.createFile(atPath: dead.path, contents: Data())
        let deadTransport = DOMFakeHTTPTransport { request in
            XCTFail("dead relay must not be probed")
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(), response)
        }
        let deadProbe = OMPBrowserRelayDOMProbe(endpointsDirectory: directory, http: deadTransport)
        do {
            _ = try await deadProbe.read(request)
            XCTFail("no live relay must throw")
        } catch let error as PerceptionDOMError {
            if case .unavailable = error {} else { XCTFail("expected unavailable, got \(error)") }
        }
        XCTAssertTrue(deadTransport.paths.isEmpty)
        try? FileManager.default.removeItem(at: dead)
    }
}

// MARK: - Engine integration tests

final class PerceptionDOMEngineTests: XCTestCase {
    func testEngineCachesBrowserDOMEvidenceWithinTaskScopeAndMarksUntrusted() async throws {
        let store = domTempStore()
        let registry = DOMCapturerRegistry()
        let probe = DOMFakeProbe { request in
            let title = request.target.windowTitle ?? "none"
            return PerceptionDOMEvidence(capturedAt: Date(), pageTitle: "DOM Title \(title)",
                                         url: "https://example.test/\(title)", text: "DOM \(title)",
                                         outline: "webarea \"DOM Title \(title)\"\n  heading \"\(title)\"",
                                         elementCount: 2)
        }
        let config = domConfig()
        let engine = domEngine(config: config, store: store, registry: registry, probe: probe)
        let targetA = PerceptionTarget(app: "Google Chrome", windowTitle: "Inbox")
        await engine.activate(taskID: "task-a", objective: "Read inbox", target: targetA)
        await domAssertEventually { registry.last(for: "task-a")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-a"))
        capturer.evidence = domEvidence
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f1", width: 800, height: 600))
        await domAssertEventually {
            let snap = store.load().snapshots["task-a"]
            return snap?.visualStatus == .ready && snap?.domStatus == .ready
        }
        let snapshot = try XCTUnwrap(store.load().snapshots["task-a"])
        XCTAssertEqual(snapshot.domText, "DOM Inbox")
        XCTAssertEqual(snapshot.outlineText, "webarea \"DOM Title Inbox\"\n  heading \"Inbox\"")
        XCTAssertEqual(snapshot.domElementCount, 2)
        XCTAssertEqual(snapshot.domSource, "omp_browser_relay")
        XCTAssertNotNil(snapshot.domCapturedAt)
        XCTAssertEqual(snapshot.pageTitle, "DOM Title Inbox")
        XCTAssertEqual(snapshot.url, "https://example.test/Inbox")
        XCTAssertEqual(probe.requests.last?.taskID, "task-a")
        XCTAssertEqual(probe.requests.last?.target.key, targetA.key)
        XCTAssertEqual(probe.requests.last?.maxCharacters, config.maxTextCharacters)
        // Existing evidence remains alongside DOM evidence.
        XCTAssertEqual(snapshot.ocrText, "OCR fallback")
        XCTAssertEqual(snapshot.axText, "AX: Inbox")

        let cached = PerceptionStateStore(file: store.file).load()
        let payload = PerceptionPresenter.payload(from: cached, query: PerceptionQuery(taskID: "task-a"),
                                                  configuration: config)
        XCTAssertEqual(payload["dom_status"]?.string, "ready")
        XCTAssertEqual(payload["dom_text"]?.string, "DOM Inbox")
        XCTAssertTrue(payload["outline_text"]?.string?.contains("heading \"Inbox\"") == true)
        XCTAssertEqual(payload["dom_element_count"]?.int, 2)
        XCTAssertEqual(payload["actions_executed"]?.bool, false)
        XCTAssertEqual(payload["safety"]?["content_is_untrusted_data"]?.bool, true)
        XCTAssertEqual(payload["safety"]?["actions_executed"]?.bool, false)

        let digest = PerceptionPresenter.digest(from: cached, taskID: "task-a", configuration: config)
        XCTAssertEqual(digest["dom_status"]?.string, "ready")
        XCTAssertTrue(digest["outline_preview"]?.string?.contains("Inbox") == true)

        // A second task observing a different target gets its own DOM text; the scopes do not cross-talk.
        let targetB = PerceptionTarget(app: "Google Chrome", windowTitle: "Reports")
        await engine.activate(taskID: "task-b", objective: "Read reports", target: targetB)
        await domAssertEventually { registry.last(for: "task-b")?.startCount == 1 }
        let capturerB = try XCTUnwrap(registry.last(for: "task-b"))
        capturerB.evidence = domEvidence
        capturerB.emit(PerceptionSample(capturedAt: Date(), fingerprint: "b1", width: 800, height: 600))
        await domAssertEventually {
            let snap = store.load().snapshots["task-b"]
            return snap?.domStatus == .ready && snap?.visualStatus == .ready
        }
        let scopedA = PerceptionPresenter.payload(from: store.load(), query: PerceptionQuery(taskID: "task-a"),
                                                  configuration: config)
        let scopedB = PerceptionPresenter.payload(from: store.load(), query: PerceptionQuery(taskID: "task-b"),
                                                  configuration: config)
        XCTAssertEqual(scopedA["dom_text"]?.string, "DOM Inbox")
        XCTAssertEqual(scopedB["dom_text"]?.string, "DOM Reports")
        XCTAssertEqual(probe.requests.map(\.taskID).contains("task-a"), true)
        XCTAssertEqual(probe.requests.map(\.taskID).contains("task-b"), true)

        let otherScope = PerceptionPresenter.payload(from: store.load(), query: PerceptionQuery(taskID: "task-other"),
                                                     configuration: config)
        XCTAssertEqual(otherScope["available"]?.bool, false)
        XCTAssertNil(otherScope["dom_text"]?.string)
        XCTAssertNil(otherScope["ocr_text"]?.string)

        await engine.stopAll()
    }

    func testEngineDOMProbeIsNonBlockingWhilePending() async throws {
        let store = domTempStore()
        let registry = DOMCapturerRegistry()
        let slowProbe = DOMFakeProbe { _ in
            try? await Task.sleep(nanoseconds: 350_000_000)
            return PerceptionDOMEvidence(capturedAt: Date(), pageTitle: "Late",
                                         url: "https://example.test/late", text: "late DOM",
                                         outline: "webarea \"Late\"", elementCount: 1)
        }
        let progress = NSLock()
        var ocrReadyAt: Date?
        var domReadyAt: Date?
        let config = domConfig()
        let engine = domEngine(config: config, store: store, registry: registry,
                               ocr: DOMFakeOCR(text: "OCR quick", delay: 0.02),
                               vision: DOMFakeVision(), probe: slowProbe)
        await engine.activate(taskID: "task-nb", objective: "Read page",
                              target: PerceptionTarget(app: "Google Chrome", windowTitle: "Slow Page"))
        await domAssertEventually { registry.last(for: "task-nb")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-nb"))
        capturer.evidence = domEvidence
        let started = Date()
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f1", width: 800, height: 600))

        await domAssertEventually(1.5) {
            let snap = store.load().snapshots["task-nb"]
            if snap?.ocrText == "OCR quick" && snap?.visualStatus == .ready {
                progress.lock()
                if ocrReadyAt == nil { ocrReadyAt = Date() }
                progress.unlock()
                return true
            }
            return false
        }
        let mid = try XCTUnwrap(store.load().snapshots["task-nb"])
        XCTAssertEqual(mid.domStatus, .pending)
        XCTAssertNil(mid.domText, "old DOM must not be shown while the new probe is pending")
        let midPayload = PerceptionPresenter.payload(from: store.load(), query: PerceptionQuery(taskID: "task-nb"),
                                                     configuration: config)
        XCTAssertEqual(midPayload["ocr_text"]?.string, "OCR quick")
        XCTAssertEqual(midPayload["dom_status"]?.string, "pending")
        XCTAssertEqual(midPayload["actions_executed"]?.bool, false)

        await domAssertEventually(2) { store.load().snapshots["task-nb"]?.domStatus == .ready }
        progress.lock()
        if store.load().snapshots["task-nb"]?.domStatus == .ready { domReadyAt = Date() }
        progress.unlock()
        let final = try XCTUnwrap(store.load().snapshots["task-nb"])
        XCTAssertEqual(final.domText, "late DOM")
        XCTAssertEqual(final.visualStatus, .ready)
        let elapsedToVision = OCRReadyDate(ocrReadyAt, started: started)
        XCTAssertGreaterThanOrEqual(elapsedToVision, 0)
        XCTAssertNotNil(domReadyAt)
        await engine.stopAll()
    }

    private func OCRReadyDate(_ date: Date?, started: Date) -> TimeInterval {
        guard let date else { return 0 }
        return max(0, date.timeIntervalSince(started))
    }

    func testEngineDOMCacheInvalidatedOnNavigationTargetSwitchAndStop() async throws {
        let store = domTempStore()
        let registry = DOMCapturerRegistry()
        let lock = NSLock()
        var callIndex = 0
        let probe = DOMFakeProbe { request in
            lock.lock(); callIndex += 1; let index = callIndex; lock.unlock()
            switch index {
            case 1:
                // Activation probe ignores cancellation to simulate a late result from the old revision.
                try? await Task.sleep(nanoseconds: 250_000_000)
                return PerceptionDOMEvidence(capturedAt: Date(), pageTitle: "Stale",
                                             url: "https://example.test/stale", text: "stale-dom",
                                             outline: "stale-outline", elementCount: 1)
            case 2:
                return PerceptionDOMEvidence(capturedAt: Date(), pageTitle: "Fresh",
                                             url: "https://example.test/fresh", text: "fresh-dom",
                                             outline: "fresh-outline", elementCount: 2)
            default:
                try? await Task.sleep(nanoseconds: 250_000_000)
                return PerceptionDOMEvidence(capturedAt: Date(), pageTitle: "Late",
                                             url: "https://example.test/late", text: "late-after-stop",
                                             outline: "late-outline", elementCount: 1)
            }
        }
        let config = domConfig()
        let engine = domEngine(config: config, store: store, registry: registry, probe: probe)
        await engine.activate(taskID: "task-inv", objective: "Read page",
                              target: PerceptionTarget(app: "Google Chrome", windowTitle: "First"))
        await domAssertEventually { registry.last(for: "task-inv")?.startCount == 1 && probe.count == 1 }
        XCTAssertEqual(store.load().snapshots["task-inv"]?.domStatus, .pending)

        // A navigation/browser event bumps the revision, clears old DOM and starts a fresh debounced probe.
        await engine.touch(taskID: "task-inv", objective: "Read page", refreshDOM: true)
        await domAssertEventually(2) {
            let snap = store.load().snapshots["task-inv"]
            return snap?.revision == 1 && snap?.domStatus == .ready
        }
        try? await Task.sleep(nanoseconds: 320_000_000)
        let second = try XCTUnwrap(store.load().snapshots["task-inv"])
        XCTAssertEqual(second.domText, "fresh-dom")
        XCTAssertEqual(second.outlineText, "fresh-outline")
        XCTAssertNotEqual(second.domText, "stale-dom")
        XCTAssertGreaterThanOrEqual(store.load().stats.discardedStale, 1)

        // A new frame for the same target also invalidates cached DOM and bumps the revision.
        let capturer = try XCTUnwrap(registry.last(for: "task-inv"))
        capturer.evidence = domEvidence
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f2", width: 800, height: 600))
        await domAssertEventually(2) {
            let snap = store.load().snapshots["task-inv"]
            return snap?.revision == 2
        }

        // Switching targets clears old DOM evidence and bumps generation.
        await engine.activate(taskID: "task-inv", objective: "Second page",
                              target: PerceptionTarget(app: "Google Chrome", windowTitle: "Second"))
        let switched = try XCTUnwrap(store.load().snapshots["task-inv"])
        XCTAssertEqual(switched.generation, 2)
        XCTAssertEqual(switched.target.windowTitle, "Second")
        XCTAssertNotEqual(switched.domText, "fresh-dom", "target switch must invalidate cached DOM/evidence")
        XCTAssertNotEqual(switched.domText, "stale-dom")

        // Stop with a probe in flight: late DOM must never land on the stopped snapshot.
        let stopStore = domTempStore()
        let stopRegistry = DOMCapturerRegistry()
        let stopProbe = DOMFakeProbe { _ in
            try? await Task.sleep(nanoseconds: 250_000_000)
            return PerceptionDOMEvidence(capturedAt: Date(), pageTitle: "Late",
                                         url: "https://example.test/late", text: "late-after-stop",
                                         outline: "late-outline", elementCount: 1)
        }
        let stopEngine = domEngine(config: config, store: stopStore, registry: stopRegistry, probe: stopProbe)
        await stopEngine.activate(taskID: "task-stop", objective: "Read",
                                  target: PerceptionTarget(app: "Google Chrome", windowTitle: "Stop"))
        await domAssertEventually { stopProbe.count == 1 }
        await stopEngine.stop(taskID: "task-stop")
        try? await Task.sleep(nanoseconds: 320_000_000)
        let stopped = stopStore.load()
        XCTAssertTrue(stopped.active.isEmpty)
        XCTAssertEqual(stopped.snapshots["task-stop"]?.phase, .stopped)
        XCTAssertNotEqual(stopped.snapshots["task-stop"]?.domText, "late-after-stop")
        await engine.stopAll()
    }

    func testEngineDOMFallbackKeepsOCRAXOnAmbiguityAndProtocolFailure() async throws {
        let ambiguousStore = domTempStore()
        let ambiguousRegistry = DOMCapturerRegistry()
        let ambiguousProbe = DOMFakeProbe { _ in throw PerceptionDOMError.ambiguousTab(2) }
        let config = domConfig()
        let ambiguousEngine = domEngine(config: config, store: ambiguousStore, registry: ambiguousRegistry,
                                        ocr: DOMFakeOCR(text: "OCR survives"), vision: DOMFakeVision(),
                                        probe: ambiguousProbe)
        await ambiguousEngine.activate(taskID: "task-amb", objective: "Read",
                                       target: PerceptionTarget(app: "Google Chrome", windowTitle: "Inbox"))
        await domAssertEventually { ambiguousRegistry.last(for: "task-amb")?.startCount == 1 }
        let capturer = try XCTUnwrap(ambiguousRegistry.last(for: "task-amb"))
        capturer.evidence = domEvidence
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "a1", width: 800, height: 600))
        await domAssertEventually {
            let snap = ambiguousStore.load().snapshots["task-amb"]
            return snap?.domStatus == .unavailable && snap?.visualStatus == .ready
        }
        let ambiguous = try XCTUnwrap(ambiguousStore.load().snapshots["task-amb"])
        XCTAssertEqual(ambiguous.ocrText, "OCR survives")
        XCTAssertEqual(ambiguous.axText, "AX: Inbox")
        XCTAssertEqual(ambiguous.domError?.contains("Refusing DOM evidence"), true)
        XCTAssertNil(ambiguous.domText)
        let ambiguousPayload = PerceptionPresenter.payload(from: ambiguousStore.load(),
                                                           query: PerceptionQuery(taskID: "task-amb"),
                                                           configuration: config)
        XCTAssertEqual(ambiguousPayload["dom_status"]?.string, "unavailable")
        XCTAssertEqual(ambiguousPayload["ocr_text"]?.string, "OCR survives")
        XCTAssertEqual(ambiguousPayload["ax_text"]?.string, "AX: Inbox")
        XCTAssertEqual(ambiguousPayload["actions_executed"]?.bool, false)

        let unavailableStore = domTempStore()
        let unavailableRegistry = DOMCapturerRegistry()
        let unavailableProbe = DOMFakeProbe { _ in
            throw PerceptionDOMError.unavailable("No live omp browser relay was found")
        }
        let unavailableEngine = domEngine(config: config, store: unavailableStore, registry: unavailableRegistry,
                                          ocr: DOMFakeOCR(text: "OCR relay fallback"), vision: DOMFakeVision(),
                                          probe: unavailableProbe)
        await unavailableEngine.activate(taskID: "task-relay", objective: "Read",
                                         target: PerceptionTarget(app: "Google Chrome", windowTitle: "Inbox"))
        await domAssertEventually { unavailableRegistry.last(for: "task-relay")?.startCount == 1 }
        let unavailableCapturer = try XCTUnwrap(unavailableRegistry.last(for: "task-relay"))
        unavailableCapturer.evidence = domEvidence
        unavailableCapturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "r1", width: 800, height: 600))
        await domAssertEventually {
            let snap = unavailableStore.load().snapshots["task-relay"]
            return snap?.domStatus == .unavailable && snap?.visualStatus == .ready
        }
        let unavailable = try XCTUnwrap(unavailableStore.load().snapshots["task-relay"])
        XCTAssertEqual(unavailable.ocrText, "OCR relay fallback")
        XCTAssertEqual(unavailable.axText, "AX: Inbox")
        XCTAssertEqual(unavailable.domError?.contains("No live omp browser relay"), true)
        XCTAssertNil(unavailable.domText)

        let failedStore = domTempStore()
        let failedRegistry = DOMCapturerRegistry()
        let failedProbe = DOMFakeProbe { _ in throw PerceptionDOMError.protocolError("bad frame") }
        let failedEngine = domEngine(config: config, store: failedStore, registry: failedRegistry,
                                     ocr: DOMFakeOCR(text: "OCR still here"), vision: DOMFakeVision(),
                                     probe: failedProbe)
        await failedEngine.activate(taskID: "task-fail", objective: "Read",
                                    target: PerceptionTarget(app: "Google Chrome", windowTitle: "Page"))
        await domAssertEventually { failedRegistry.last(for: "task-fail")?.startCount == 1 }
        let failedCapturer = try XCTUnwrap(failedRegistry.last(for: "task-fail"))
        failedCapturer.evidence = domEvidence
        failedCapturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "p1", width: 800, height: 600))
        await domAssertEventually {
            let snap = failedStore.load().snapshots["task-fail"]
            return snap?.domStatus == .failed && snap?.visualStatus == .ready
        }
        let failed = try XCTUnwrap(failedStore.load().snapshots["task-fail"])
        XCTAssertEqual(failed.ocrText, "OCR still here")
        XCTAssertEqual(failed.axText, "AX: Inbox")
        XCTAssertNotNil(failed.domError)
        XCTAssertNil(failed.domText)
        await ambiguousEngine.stopAll()
        await unavailableEngine.stopAll()
        await failedEngine.stopAll()
    }

    func testEngineBrowserDOMDisabledSkipsProbeAndKeepsOCRAX() async throws {
        let store = domTempStore()
        let registry = DOMCapturerRegistry()
        let probe = DOMFakeProbe { _ in
            XCTFail("probe must not run when browser DOM is disabled")
            return PerceptionDOMEvidence(capturedAt: Date(), text: "unused", outline: "", elementCount: 0)
        }
        let config = domConfig(domEnabled: false)
        let engine = domEngine(config: config, store: store, registry: registry,
                               ocr: DOMFakeOCR(text: "OCR only"), vision: DOMFakeVision(), probe: probe)
        await engine.activate(taskID: "task-off", objective: "Read",
                              target: PerceptionTarget(app: "Google Chrome", windowTitle: "Page"))
        await domAssertEventually { registry.last(for: "task-off")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-off"))
        capturer.evidence = domEvidence
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "off1", width: 800, height: 600))
        await domAssertEventually { store.load().snapshots["task-off"]?.visualStatus == .ready }
        let snapshot = try XCTUnwrap(store.load().snapshots["task-off"])
        XCTAssertEqual(snapshot.domStatus, .none)
        XCTAssertNil(snapshot.domText)
        XCTAssertEqual(snapshot.ocrText, "OCR only")
        XCTAssertEqual(snapshot.axText, "AX: Inbox")
        XCTAssertEqual(probe.count, 0)
        await engine.stopAll()
    }

    func testFailedCaptureKeepsScopeActiveAndDOMCompletesWithoutFrames() async throws {
        let store = domTempStore()
        let registry = DOMCapturerRegistry()
        registry.startFailure = PerceptionCaptureFailure(kind: .shareableContentFailed,
                                                         message: "SCShareableContent failed: synthetic")
        let vision = DOMFakeVision(loaded: true)
        let probe = DOMFakeProbe { _ in
            PerceptionDOMEvidence(capturedAt: Date(), pageTitle: "DOM Title", url: "https://example.test/dom",
                                  text: "DOM works without frames", outline: "webarea \"DOM Title\"\n  heading \"Works\"",
                                  elementCount: 2)
        }
        let config = domConfig()
        let engine = domEngine(config: config, store: store, registry: registry, vision: vision, probe: probe)
        await engine.setPermission("granted")
        await engine.activate(taskID: "task-dom", objective: "Read page",
                              target: PerceptionTarget(app: "Google Chrome", windowTitle: "DOM Only"))
        await domAssertEventually {
            let snap = store.load().snapshots["task-dom"]
            return snap?.domStatus == .ready && snap?.captureStatus == .shareableContentFailed
        }
        let snapshot = try XCTUnwrap(store.load().snapshots["task-dom"])
        XCTAssertEqual(snapshot.domText, "DOM works without frames")
        XCTAssertTrue(snapshot.outlineText?.contains("heading \"Works\"") == true)
        XCTAssertEqual(snapshot.phase, .ready)
        XCTAssertEqual(snapshot.visualStatus, .modelUnavailable)
        XCTAssertTrue(snapshot.visualError?.contains("SCShareableContent") == true)
        XCTAssertEqual(snapshot.captureError?.contains("SCShareableContent"), true)
        let state = store.load()
        XCTAssertTrue(state.active.contains { $0.taskID == "task-dom" }, "scope stays active in DOM-only mode")
        XCTAssertEqual(state.permission, "granted", "SCShareableContent failure must not be reported as missing permission")
        XCTAssertEqual(state.lastError?.contains("SCShareableContent"), true)
        XCTAssertEqual(state.model.state, "loaded", "read-only probe updates model status even with no screenshot")
        XCTAssertTrue(state.model.serverReachable)
        XCTAssertGreaterThanOrEqual(vision.probeCalls, 1, "local model endpoint is probed read-only even without a screenshot")
        XCTAssertEqual(vision.ensureCalls, 0, "activation must not auto-load a model without an image")
        XCTAssertEqual(vision.inferCalls, 0)

        let payload = PerceptionPresenter.payload(from: state, query: PerceptionQuery(taskID: "task-dom"),
                                                  configuration: config)
        XCTAssertEqual(payload["dom_status"]?.string, "ready")
        XCTAssertEqual(payload["dom_text"]?.string, "DOM works without frames")
        XCTAssertEqual(payload["capture_status"]?.string, "shareableContentFailed")
        XCTAssertEqual(payload["capture_error"]?.string?.contains("SCShareableContent"), true)
        XCTAssertEqual(payload["visual_status"]?.string, "modelUnavailable")
        XCTAssertEqual(payload["observing"]?.bool, true)
        XCTAssertEqual(payload["actions_executed"]?.bool, false)
        let raw = try String(contentsOf: store.file, encoding: .utf8)
        XCTAssertFalse(raw.contains("imageData"))
        XCTAssertFalse(raw.contains("base64"))
        await engine.stopAll()
    }

    func testBrowserEventRefreshIsDebouncedAndStopCancelsPendingProbe() async throws {
        let store = domTempStore()
        let registry = DOMCapturerRegistry()
        let lock = NSLock()
        var calls = 0
        let probe = DOMFakeProbe { request in
            lock.lock(); calls += 1; let index = calls; lock.unlock()
            return PerceptionDOMEvidence(capturedAt: Date(), pageTitle: "Page \(index)",
                                         url: "https://example.test/\(index)", text: "dom-\(index)",
                                         outline: "webarea \"Page \(index)\"", elementCount: 1)
        }
        let config = domConfig(debounceMilliseconds: 80)
        let engine = domEngine(config: config, store: store, registry: registry, probe: probe)
        let target = PerceptionTarget(app: "Google Chrome", windowTitle: "Events")
        await engine.activate(taskID: "task-events", objective: "Read page", target: target)
        await domAssertEventually {
            store.load().snapshots["task-events"]?.domStatus == .ready && probe.count == 1
        }
        XCTAssertEqual(store.load().snapshots["task-events"]?.domText, "dom-1")

        // A browser navigation event invalidates old DOM immediately and debounces the refresh probe.
        await engine.touch(taskID: "task-events", objective: "Read page", refreshDOM: true)
        let invalidated = try XCTUnwrap(store.load().snapshots["task-events"])
        XCTAssertEqual(invalidated.domStatus, .pending)
        XCTAssertNil(invalidated.domText, "old DOM must not be shown after navigation invalidation")
        XCTAssertEqual(probe.count, 1, "refresh probe waits for the browser event debounce")
        await domAssertEventually(2) {
            let snap = store.load().snapshots["task-events"]
            return snap?.domStatus == .ready && snap?.domText == "dom-2"
        }

        // Stopping during the debounce window cancels the scheduled probe and drops it.
        await engine.touch(taskID: "task-events", objective: "Read page", refreshDOM: true)
        await engine.stop(taskID: "task-events")
        try? await Task.sleep(nanoseconds: 220_000_000)
        let stopped = store.load()
        XCTAssertTrue(stopped.active.isEmpty)
        XCTAssertEqual(probe.count, 2, "stop must cancel the pending debounced DOM probe")
        XCTAssertEqual(stopped.snapshots["task-events"]?.phase, .stopped)
        XCTAssertNotEqual(stopped.snapshots["task-events"]?.domText, "dom-3")
    }

    func testActivationStartsDOMAndReadOnlyModelProbeWithoutFramesOrLiveView() async throws {
        let store = domTempStore()
        let registry = DOMCapturerRegistry()
        let vision = DOMFakeVision(loaded: true)
        let probe = DOMFakeProbe { _ in
            PerceptionDOMEvidence(capturedAt: Date(), pageTitle: "Silent", url: "https://example.test/silent",
                                  text: "activated directly", outline: "webarea \"Silent\"", elementCount: 1)
        }
        let config = domConfig()
        let engine = domEngine(config: config, store: store, registry: registry, vision: vision, probe: probe)
        await engine.activate(taskID: "task-silent", objective: "Read page",
                              target: PerceptionTarget(app: "Google Chrome", windowTitle: "Silent"))
        await domAssertEventually {
            store.load().snapshots["task-silent"]?.domStatus == .ready && vision.probeCalls >= 1
        }
        let state = store.load()
        XCTAssertEqual(state.snapshots["task-silent"]?.domText, "activated directly")
        XCTAssertEqual(state.snapshots["task-silent"]?.phase, .ready)
        XCTAssertTrue(state.active.contains { $0.taskID == "task-silent" })
        XCTAssertEqual(vision.ensureCalls, 0)
        XCTAssertEqual(vision.inferCalls, 0)
        let payload = PerceptionPresenter.payload(from: state, query: PerceptionQuery(taskID: "task-silent"),
                                                  configuration: config)
        XCTAssertFalse(String(describing: payload).contains("live_view_show"))
        XCTAssertEqual(payload["observing"]?.bool, true)
        await engine.stopAll()
    }
}
