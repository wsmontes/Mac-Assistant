import XCTest
import Network
@testable import AssistantCore

// MARK: - Fakes

private final class FakeCapturer: PerceptionCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var _startCount = 0
    private var _stopCount = 0
    private var _evidence: PerceptionEvidence?
    private var _target: PerceptionTarget?
    private var sampleHandler: (@Sendable (PerceptionSample) -> Void)?
    private var errorHandler: (@Sendable (PerceptionCaptureFailure) -> Void)?

    var startFailure: PerceptionCaptureFailure?

    var startCount: Int { lock.lock(); defer { lock.unlock() }; return _startCount }
    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return _stopCount }
    var evidence: PerceptionEvidence? {
        get { lock.lock(); defer { lock.unlock() }; return _evidence }
        set { lock.lock(); _evidence = newValue; lock.unlock() }
    }
    var target: PerceptionTarget? { lock.lock(); defer { lock.unlock() }; return _target }

    func start(target: PerceptionTarget, intervalMilliseconds: Int,
               onSample: @escaping @Sendable (PerceptionSample) -> Void,
               onError: @escaping @Sendable (PerceptionCaptureFailure) -> Void) async -> PerceptionCaptureFailure? {
        lock.lock()
        _startCount += 1
        _target = target
        sampleHandler = onSample
        errorHandler = onError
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

    func fail(_ failure: PerceptionCaptureFailure) {
        lock.lock(); let handler = errorHandler; lock.unlock()
        handler?(failure)
    }
}

private final class CapturerRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [FakeCapturer] = []
    private var ids: [String] = []
    var startFailure: PerceptionCaptureFailure?

    func make(_ taskID: String) -> FakeCapturer {
        let capturer = FakeCapturer()
        lock.lock(); capturer.startFailure = startFailure; list.append(capturer); ids.append(taskID); lock.unlock()
        return capturer
    }

    var all: [FakeCapturer] { lock.lock(); defer { lock.unlock() }; return list }
    func last(for taskID: String) -> FakeCapturer? {
        lock.lock(); defer { lock.unlock() }
        guard let index = ids.lastIndex(of: taskID) else { return nil }
        return list[index]
    }
}

private final class FakeOCR: PerceptionOCR, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var text: String
    var delay: TimeInterval = 0
    var failure: Error?

    init(text: String = "Synthetic page text") { self.text = text }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }

    func recognize(imageData: Data) async throws -> PerceptionOCRResult {
        lock.lock(); _calls += 1; let delay = delay; let failure = failure; let text = text; lock.unlock()
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        if let failure { throw failure }
        return PerceptionOCRResult(text: text, confidence: 0.9)
    }
}

private final class FakeVision: UITarsInferring, @unchecked Sendable {
    private let lock = NSLock()
    private var status: PerceptionModelStatus
    private var _inferCalls = 0
    private var _ensureCalls = 0
    private var _unloadCalls = 0
    private var _active = 0
    private var _maxActive = 0
    private var _cancelled = 0
    private var _lastObjective: String?
    private var _lastImageData: Data?
    var delay: TimeInterval = 0
    var result: Result<UITarsInferenceResult, Error>?
    var onInferStarted: (@Sendable () -> Void)?

    init(loaded: Bool = true) {
        status = PerceptionModelStatus(model: "ui-tars-1.5-7b", endpoint: "http://127.0.0.1:1234/v1",
                                       serverReachable: true, available: true, loaded: loaded,
                                       loadedModels: loaded ? ["ui-tars-1.5-7b"] : [],
                                       state: loaded ? "loaded" : "notLoaded")
    }

    var inferCalls: Int { lock.lock(); defer { lock.unlock() }; return _inferCalls }
    var ensureCalls: Int { lock.lock(); defer { lock.unlock() }; return _ensureCalls }
    var unloadCalls: Int { lock.lock(); defer { lock.unlock() }; return _unloadCalls }
    var cancelledCalls: Int { lock.lock(); defer { lock.unlock() }; return _cancelled }
    var maxActive: Int { lock.lock(); defer { lock.unlock() }; return _maxActive }
    var lastObjective: String? { lock.lock(); defer { lock.unlock() }; return _lastObjective }
    var lastImageData: Data? { lock.lock(); defer { lock.unlock() }; return _lastImageData }

    func setStatus(_ status: PerceptionModelStatus) {
        lock.lock(); self.status = status; lock.unlock()
    }

    func probe(configuration: PerceptionConfiguration) async -> PerceptionModelStatus {
        lock.lock(); defer { lock.unlock() }; return status
    }

    func ensureLoaded(configuration: PerceptionConfiguration) async -> PerceptionModelStatus {
        lock.lock(); _ensureCalls += 1; let value = status; lock.unlock()
        return value
    }

    func infer(imageData: Data, imageWidth: Int, imageHeight: Int, objective: String, context: String?,
               configuration: PerceptionConfiguration) async throws -> UITarsInferenceResult {
        lock.lock()
        _inferCalls += 1
        _active += 1
        _maxActive = max(_maxActive, _active)
        _lastObjective = objective
        _lastImageData = imageData
        let delay = self.delay
        let result = self.result
        let callback = onInferStarted
        lock.unlock()
        callback?()
        if delay > 0 {
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                lock.lock(); _cancelled += 1; _active -= 1; lock.unlock()
                throw CancellationError()
            }
        }
        lock.lock(); _active -= 1; lock.unlock()
        if let result { return try result.get() }
        let suggestion = UITarsActionParser.parse("Thought: Click continue.\nAction: click(start_box='<|box_start|>(200,150)<|box_end|>')",
                                                  imageWidth: imageWidth, imageHeight: imageHeight)
        return UITarsInferenceResult(raw: suggestion.raw, suggestion: suggestion, model: configuration.model,
                                     latencyMs: Int(delay * 1000))
    }

    func unloadOwnedIfSafe(configuration: PerceptionConfiguration, activeScopes: Int) async {
        lock.lock(); _unloadCalls += 1; lock.unlock()
    }
}

private final class StubTransport: PerceptionHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock(); _requests.append(request); lock.unlock()
        return try await handler(request)
    }

    static func response(_ request: URLRequest, status: Int = 200, json: String) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(json.utf8), response)
    }
}

private final class FakeModelServerState: @unchecked Sendable {
    private let lock = NSLock()
    let model: String
    var loaded = false
    var otherLoaded = false
    var responseContent = "Thought: Click continue.\nAction: click(start_box='<|box_start|>(316,258)<|box_end|>')"

    init(model: String) { self.model = model }

    func modelsJSON() -> String {
        lock.lock(); defer { lock.unlock() }
        var entries = ["{\"id\":\"\(model)\",\"state\":\"\(loaded ? "loaded" : "not-loaded")\"}"]
        if otherLoaded { entries.append("{\"id\":\"another-model\",\"state\":\"loaded\"}") }
        return "{\"data\":[\(entries.joined(separator: ","))]}"
    }

    func chatJSON() -> String {
        lock.lock(); defer { lock.unlock() }
        let escaped = responseContent.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "{\"choices\":[{\"message\":{\"content\":\"\(escaped)\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
    }
}

private final class RunnerLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var onLoad: (@Sendable () -> Void)?

    var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return _calls }
    func record(_ arguments: [String]) {
        lock.lock(); _calls.append(arguments); lock.unlock()
    }
}

// MARK: - Helpers

private func tempStore() -> PerceptionStateStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("perception-tests-\(UUID().uuidString)")
    return PerceptionStateStore(file: directory.appendingPathComponent("state.json"))
}

private func makeConfig(enabled: Bool = true,
                        endpoint: String = "http://127.0.0.1:1234/v1",
                        debounceMilliseconds: Int = 0,
                        minIntervalMilliseconds: Int = 0,
                        timeoutSeconds: Double = 5,
                        autoLoad: Bool = false,
                        unloadAfter: Int = 0,
                        maxAge: Double = 30,
                        idleTimeout: Double = 60,
                        maxScopes: Int = 2,
                        maxText: Int = 1000,
                        minAvailableMemoryGB: Int = 5) -> PerceptionConfiguration {
    PerceptionConfiguration(enabled: enabled, model: "ui-tars-1.5-7b",
                            endpoint: URL(string: endpoint)!, autoLoadModel: autoLoad,
                            unloadOwnedAfterSeconds: unloadAfter, inferenceTimeoutSeconds: timeoutSeconds,
                            debounceMilliseconds: debounceMilliseconds, minIntervalMilliseconds: minIntervalMilliseconds,
                            maxObservationAgeSeconds: maxAge, idleTimeoutSeconds: idleTimeout, maxScopes: maxScopes,
                            maxTextCharacters: maxText, contextTokens: 1024, captureIntervalMilliseconds: 500,
                            minAvailableMemoryGB: minAvailableMemoryGB, defaultBrowserApp: "Google Chrome")
}

private func makeEngine(config: PerceptionConfiguration,
                        store: PerceptionStateStore,
                        registry: CapturerRegistry,
                        ocr: FakeOCR = FakeOCR(),
                        vision: FakeVision) -> PerceptionEngine {
    let dependencies = PerceptionEngine.Dependencies(
        store: store,
        configuration: { config },
        capturerFactory: { taskID in registry.make(taskID) },
        ocr: ocr,
        vision: vision
    )
    return PerceptionEngine(dependencies: dependencies)
}

private func waitFor(_ timeout: TimeInterval = 4, _ condition: @escaping @Sendable () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private func assertEventually(_ timeout: TimeInterval = 4, file: StaticString = #filePath, line: UInt = #line,
                             _ condition: @escaping @Sendable () -> Bool) async {
    let satisfied = await waitFor(timeout, condition)
    XCTAssertTrue(satisfied, file: file, line: line)
}

private let syntheticPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y9Z0xQAAAAASUVORK5CYII=")!
private let sampleTarget = PerceptionTarget(app: "Google Chrome", windowTitle: "Example")
private let sampleEvidence = PerceptionEvidence(capturedAt: Date(), width: 800, height: 600,
                                               imageData: syntheticPNG, axText: "AX: Continue button",
                                               pageTitle: "Example", url: "https://example.test/")

// MARK: - Tests

final class PerceptionCoreTests: XCTestCase {
    func testDebouncerCoalescesLatestAndEnforcesMinimumInterval() {
        let start = Date(timeIntervalSince1970: 1_000)
        var debouncer = PerceptionDebouncer(debounce: 0.2, minInterval: 0.5)

        let first = debouncer.note(digest: "a", at: start)
        XCTAssertEqual(first.action, .schedule)
        XCTAssertEqual(first.deadline, start.addingTimeInterval(0.2))

        let second = debouncer.note(digest: "b", at: start.addingTimeInterval(0.05))
        XCTAssertEqual(second.action, .schedule)
        XCTAssertEqual(second.deadline, start.addingTimeInterval(0.25))

        let third = debouncer.note(digest: "c", at: start.addingTimeInterval(0.1))
        XCTAssertEqual(third.action, .schedule)
        XCTAssertEqual(third.deadline?.timeIntervalSince(start) ?? 0, 0.3, accuracy: 0.0001)

        XCTAssertEqual(debouncer.flush(at: start.addingTimeInterval(0.29)).action, .schedule)
        XCTAssertEqual(debouncer.flush(at: start.addingTimeInterval(0.301)).action, .emit)

        XCTAssertEqual(debouncer.note(digest: "c", at: start.addingTimeInterval(0.31)).action, .ignoreUnchanged)

        let fourth = debouncer.note(digest: "d", at: start.addingTimeInterval(0.35))
        XCTAssertEqual(fourth.action, .schedule)
        XCTAssertEqual(fourth.deadline?.timeIntervalSince(start) ?? 0, 0.801, accuracy: 0.001, "minimum interval since last emission")
        XCTAssertEqual(debouncer.flush(at: start.addingTimeInterval(0.79)).action, .schedule)
        XCTAssertEqual(debouncer.flush(at: start.addingTimeInterval(0.8011)).action, .emit)

        debouncer.reset()
        XCTAssertFalse(debouncer.hasPending)
        XCTAssertEqual(debouncer.note(digest: "d", at: start.addingTimeInterval(0.81)).action, .schedule)
        XCTAssertEqual(debouncer.flush(at: start.addingTimeInterval(1.02)).action, .emit)
    }

    func testFingerprintAndChangeDetection() {
        let gray = [UInt8](repeating: 10, count: 100)
        let other = [UInt8](repeating: 11, count: 100)
        XCTAssertEqual(PerceptionFingerprint.hash(grayscale: gray), PerceptionFingerprint.hash(grayscale: gray))
        XCTAssertNotEqual(PerceptionFingerprint.hash(grayscale: gray), PerceptionFingerprint.hash(grayscale: other))
        XCTAssertEqual(PerceptionFingerprint.meanDifference(gray, gray), 0)
        XCTAssertGreaterThan(PerceptionFingerprint.meanDifference(gray, other), 0)

        var bgra = [UInt8](repeating: 0, count: 4 * 4 * 4)
        bgra[0] = 255
        let first = bgra.withUnsafeBytes { PerceptionFingerprint.bgra(bytes: $0, width: 4, height: 4) }
        bgra[0] = 0
        let second = bgra.withUnsafeBytes { PerceptionFingerprint.bgra(bytes: $0, width: 4, height: 4) }
        XCTAssertNotNil(first)
        XCTAssertNotEqual(first, second)
    }

    func testUITarsSmartResizeMatchesValidatedLabDimensions() {
        XCTAssertEqual(UITarsGeometry.smartResize(height: 620, width: 900)?.width, 896)
        XCTAssertEqual(UITarsGeometry.smartResize(height: 620, width: 900)?.height, 616)
        XCTAssertEqual(UITarsGeometry.smartResize(height: 600, width: 800)?.width, 812)
        XCTAssertEqual(UITarsGeometry.smartResize(height: 600, width: 800)?.height, 588)
        XCTAssertEqual(UITarsGeometry.smartResize(height: 500, width: 300)?.width, 308)
        XCTAssertEqual(UITarsGeometry.smartResize(height: 500, width: 300)?.height, 504)
        XCTAssertNil(UITarsGeometry.smartResize(height: 0, width: 100))
    }

    func testUITarsParserHandlesOfficialOutputsWithoutExecuting() {
        let clickText = "Thought: Click the Continue button.\nAction: click(start_box='<|box_start|>(431,459)<|box_end|>')"
        let click = UITarsActionParser.parse(clickText, imageWidth: 900, imageHeight: 620)
        XCTAssertTrue(click.parsed)
        XCTAssertEqual(click.action, "click")
        XCTAssertEqual(click.thought, "Click the Continue button.")
        let expectedX = 431.0 / 896.0
        let expectedY = 459.0 / 616.0
        XCTAssertEqual(click.pointNormalized?[0] ?? 0, expectedX, accuracy: 0.0001)
        XCTAssertEqual(click.pointNormalized?[1] ?? 0, expectedY, accuracy: 0.0001)
        XCTAssertEqual(click.pointPixel?[0] ?? 0, expectedX * 900, accuracy: 0.01)
        XCTAssertEqual(click.pointPixel?[1] ?? 0, expectedY * 620, accuracy: 0.01)

        let type = UITarsActionParser.parse("Thought: Fill email.\nAction: type(content='a\\'b\\nnext')")
        XCTAssertTrue(type.parsed)
        XCTAssertEqual(type.action, "type")
        XCTAssertEqual(type.content, "a'b\nnext")

        let scroll = UITarsActionParser.parse("Thought: Scroll.\nAction: scroll(start_box='<|box_start|>(874,392)<|box_end|>', direction='down')")
        XCTAssertTrue(scroll.parsed)
        XCTAssertEqual(scroll.action, "scroll")
        XCTAssertEqual(scroll.direction, "down")

        let finish = UITarsActionParser.parse("Thought: Done.\nAction: finished()")
        XCTAssertTrue(finish.parsed)
        XCTAssertEqual(finish.action, "finished")

        let malformed = UITarsActionParser.parse("not an action at all")
        XCTAssertFalse(malformed.parsed)
        XCTAssertNotNil(malformed.parseError)

        let missingCoords = UITarsActionParser.parse("Thought: Click.\nAction: click()")
        XCTAssertFalse(missingCoords.parsed)
        XCTAssertEqual(missingCoords.parseError, "missing coordinates")

        let drag = UITarsActionParser.parse("Thought: Drag.\nAction: drag(start_box='<|box_start|>(10,20)<|box_end|>', end_box='<|box_start|>(30,40)<|box_end|>')", imageWidth: 800, imageHeight: 600)
        XCTAssertTrue(drag.parsed)
        XCTAssertEqual(drag.action, "drag")
        XCTAssertNotNil(drag.endPointPixel)
    }

    func testActivationPolicyOnlyForExplicitBrowserWindowOperations() {
        XCTAssertNil(PerceptionActivationPolicy.detect(name: "bash", title: "Run command", kind: "execute",
                                                       rawInput: ["command": "ls"], defaultBrowserApp: "Google Chrome"))
        let live = PerceptionActivationPolicy.detect(
            name: "mcp__mac_assistant__live_view_show", title: "Live view", kind: "other",
            rawInput: ["app": "Google Chrome", "window": "Example", "caption": "Opening checkout"],
            defaultBrowserApp: "Google Chrome")
        XCTAssertEqual(live?.target.app, "Google Chrome")
        XCTAssertEqual(live?.target.windowTitle, "Example")
        XCTAssertEqual(live?.context, "Opening checkout")

        let browser = PerceptionActivationPolicy.detect(
            name: "navigate_browser", title: "Navigate browser", kind: "execute",
            rawInput: ["url": "https://example.test", "window": "Example"],
            defaultBrowserApp: "Google Chrome")
        XCTAssertEqual(browser?.target.app, "Google Chrome")
        XCTAssertEqual(browser?.target.url, "https://example.test")

        let computerUse = PerceptionActivationPolicy.detect(
            name: "observe_ui", title: "Observe Chrome", kind: "read", rawInput: [:],
            defaultBrowserApp: "Google Chrome")
        XCTAssertEqual(computerUse?.target.app, "Google Chrome")

        // A generic shell command whose title happens to mention a browser must not start observation.
        XCTAssertNil(PerceptionActivationPolicy.detect(
            name: "bash", title: "Check browser docs", kind: "execute",
            rawInput: ["command": "echo browser"], defaultBrowserApp: "Google Chrome"))
    }

    func testCacheBoundsTTLAndPresenterSafetyFreshness() {
        let store = tempStore()
        var state = PerceptionState.empty(at: Date(timeIntervalSince1970: 1_000))
        let target = PerceptionTarget(app: "Google Chrome", windowTitle: "Page")
        state.active = [PerceptionScope(taskID: "task-1", objective: "Buy a book", context: "checkout", target: target,
                                        generation: 2, revision: 3, phase: .ready,
                                        startedAt: Date(timeIntervalSince1970: 1_000),
                                        lastActivityAt: Date(timeIntervalSince1970: 1_000))]
        let longOCR = "price 24.90 " + String(repeating: "z", count: 150)
        var snapshot = PerceptionSnapshot(taskID: "task-1", objective: "Buy a book", context: "checkout", target: target,
                                          generation: 2, revision: 3, captureAt: Date(timeIntervalSince1970: 1_000),
                                          updatedAt: Date(timeIntervalSince1970: 1_000), phase: .ready,
                                          changeDigest: "abc", ocrText: longOCR, axText: "AX Continue",
                                          visualStatus: .ready)
        snapshot.suggestion = UITarsActionParser.parse("Thought: Click.\nAction: click(start_box='<|box_start|>(10,10)<|box_end|>')")
        state.snapshots["task-1"] = snapshot
        state.recency = ["task-1"]
        store.save(state)

        let config = makeConfig(maxAge: 30, maxText: 5)
        let fresh = PerceptionPresenter.payload(from: store.load(),
                                                query: PerceptionQuery(taskID: "task-1", maxCharacters: 500),
                                                configuration: config,
                                                now: Date(timeIntervalSince1970: 1_001))
        XCTAssertEqual(fresh["task_id"]?.string, "task-1")
        XCTAssertEqual(fresh["objective"]?.string, "Buy a book")
        XCTAssertEqual(fresh["context"]?.string, "checkout")
        XCTAssertEqual(fresh["stale"]?.bool, false)
        XCTAssertEqual(fresh["freshness_ms"]?.int, 1000)
        XCTAssertEqual(fresh["ocr_text"]?.string, longOCR)
        XCTAssertEqual(fresh["actions_executed"]?.bool, false)
        XCTAssertEqual(fresh["safety"]?["content_is_untrusted_data"]?.bool, true)
        XCTAssertEqual(fresh["suggestion"]?["executes_actions"]?.bool, false)

        let stale = PerceptionPresenter.payload(from: store.load(),
                                                query: PerceptionQuery(taskID: "task-1"),
                                                configuration: config,
                                                now: Date(timeIntervalSince1970: 1_040))
        XCTAssertEqual(stale["stale"]?.bool, true)

        let truncated = PerceptionPresenter.payload(from: store.load(),
                                                    query: PerceptionQuery(taskID: "task-1", maxCharacters: 100),
                                                    configuration: config,
                                                    now: Date(timeIntervalSince1970: 1_001))
        XCTAssertEqual(truncated["ocr_text"]?.string, String(longOCR.prefix(100)))
        XCTAssertEqual(truncated["text_truncated"]?.bool, true)

        var inactive = store.load()
        inactive.active = []
        store.save(inactive)
        let stopped = PerceptionPresenter.payload(from: store.load(), query: PerceptionQuery(taskID: "task-1"),
                                                  configuration: config, now: Date(timeIntervalSince1970: 1_001))
        XCTAssertEqual(stopped["observing"]?.bool, false)
        XCTAssertEqual(stopped["stale"]?.bool, true)

        // Bounded retention drops old inactive snapshots.
        var pruned = PerceptionState.empty()
        for index in 0..<10 {
            let id = "old-\(index)"
            pruned.snapshots[id] = PerceptionSnapshot(taskID: id, objective: "old", target: target, generation: 1, revision: 1,
                                                      captureAt: Date(timeIntervalSince1970: 10), updatedAt: Date(timeIntervalSince1970: 10),
                                                      phase: .ready, changeDigest: "x")
            pruned.recency.append(id)
        }
        pruned.prune(maxSnapshots: 3, maxAge: 30, now: Date(timeIntervalSince1970: 1000))
        XCTAssertLessThanOrEqual(pruned.snapshots.count, 3)
    }

    func testEngineActivationDebounceStoresCachedEvidence() async throws {
        let store = tempStore()
        let registry = CapturerRegistry()
        let ocr = FakeOCR(text: "Checkout total 24.90")
        let vision = FakeVision(loaded: true)
        // Leave room for the runner to resume the 10 ms sleep between frames under CI load.
        let config = makeConfig(debounceMilliseconds: 250, minIntervalMilliseconds: 0)
        let engine = makeEngine(config: config, store: store, registry: registry, ocr: ocr, vision: vision)

        let target = sampleTarget
        let activated = await engine.activate(taskID: "task-1", objective: "Buy the book", context: "cart", target: target)
        XCTAssertTrue(activated)
        await assertEventually { registry.last(for: "task-1")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-1"))
        capturer.evidence = sampleEvidence

        let first = PerceptionSample(capturedAt: Date(), fingerprint: "frame-1", width: 800, height: 600)
        capturer.emit(first)
        await assertEventually { store.load().snapshots["task-1"]?.visualStatus == .ready }
        let snapshot = try XCTUnwrap(store.load().snapshots["task-1"])
        XCTAssertEqual(snapshot.taskID, "task-1")
        XCTAssertEqual(snapshot.objective, "Buy the book")
        XCTAssertEqual(snapshot.context, "cart")
        XCTAssertEqual(snapshot.target.app, "Google Chrome")
        XCTAssertEqual(snapshot.ocrText, "Checkout total 24.90")
        XCTAssertEqual(snapshot.axText, "AX: Continue button")
        XCTAssertEqual(snapshot.suggestion?.action, "click")
        XCTAssertEqual(snapshot.generation, 1)
        XCTAssertEqual(snapshot.revision, 1)
        let firstOCRCalls = ocr.calls
        let firstInferCalls = vision.inferCalls

        // Stable duplicate frame is ignored by the debouncer: no duplicate OCR or inference.
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "frame-1", width: 800, height: 600))
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(ocr.calls, firstOCRCalls)
        XCTAssertEqual(vision.inferCalls, firstInferCalls)

        // A burst of changes coalesces to the latest frame.
        capturer.evidence = PerceptionEvidence(capturedAt: Date(), width: 800, height: 600,
                                              imageData: syntheticPNG, axText: "AX: New page",
                                              pageTitle: "Next", url: "https://example.test/next")
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "frame-2", width: 800, height: 600))
        try? await Task.sleep(nanoseconds: 10_000_000)
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "frame-3", width: 800, height: 600))
        await assertEventually { store.load().snapshots["task-1"]?.changeDigest == "frame-3" && store.load().snapshots["task-1"]?.visualStatus == .ready }
        XCTAssertEqual(store.load().snapshots["task-1"]?.axText, "AX: New page")
        XCTAssertEqual(ocr.calls, firstOCRCalls + 1, "the burst should produce one observation for the latest frame")

        // Repeating activation for the same task/target does not start a second capture.
        _ = await engine.activate(taskID: "task-1", objective: "Buy the book", context: "cart drawer", target: target)
        XCTAssertEqual(capturer.startCount, 1)
        XCTAssertEqual(store.load().active.first?.context, "cart drawer")

        // Position is cached on disk and readable immediately by a separate store (MCP helper model).
        let cached = PerceptionStateStore(file: store.file).load()
        let payload = PerceptionPresenter.payload(from: cached, query: PerceptionQuery(taskID: "task-1"),
                                                  configuration: config)
        XCTAssertEqual(payload["available"]?.bool, true)
        XCTAssertEqual(payload["objective"]?.string, "Buy the book")
        XCTAssertEqual(payload["ocr_text"]?.string, "Checkout total 24.90")
        XCTAssertEqual(payload["actions_executed"]?.bool, false)

        await engine.stop(taskID: "task-1", reason: "test")
        XCTAssertEqual(capturer.stopCount, 1)
        XCTAssertTrue(store.load().active.isEmpty)
        XCTAssertEqual(store.load().snapshots["task-1"]?.phase, .stopped)
    }

    func testEngineTargetSwitchAndStopDiscardStaleResults() async throws {
        let store = tempStore()
        let registry = CapturerRegistry()
        let vision = FakeVision(loaded: true)
        vision.delay = 0.20
        let config = makeConfig()
        let engine = makeEngine(config: config, store: store, registry: registry, vision: vision)

        await engine.activate(taskID: "task-1", objective: "First page", target: sampleTarget)
        await assertEventually { registry.last(for: "task-1")?.startCount == 1 }
        let firstCapturer = try XCTUnwrap(registry.last(for: "task-1"))
        firstCapturer.evidence = sampleEvidence
        firstCapturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "old-frame", width: 800, height: 600))
        await assertEventually { vision.inferCalls == 1 }

        // Switch target while the first inference is still running. Its result must not land on the new target.
        let otherTarget = PerceptionTarget(app: "Google Chrome", windowTitle: "Second window")
        await engine.activate(taskID: "task-1", objective: "Second page", target: otherTarget)
        XCTAssertEqual(firstCapturer.stopCount, 1)
        await assertEventually { registry.all.count == 2 && registry.last(for: "task-1")?.startCount == 1 }
        let secondCapturer = try XCTUnwrap(registry.last(for: "task-1"))
        secondCapturer.evidence = sampleEvidence
        secondCapturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "new-frame", width: 800, height: 600))
        await assertEventually { store.load().snapshots["task-1"]?.changeDigest == "new-frame" }
        await assertEventually { store.load().snapshots["task-1"]?.generation == 2 && store.load().snapshots["task-1"]?.visualStatus == .ready }
        // Wait for the old inference to finish and be discarded.
        try? await Task.sleep(nanoseconds: 260_000_000)
        let snapshot = try XCTUnwrap(store.load().snapshots["task-1"])
        XCTAssertEqual(snapshot.target.windowTitle, "Second window")
        XCTAssertEqual(snapshot.generation, 2)
        XCTAssertEqual(snapshot.objective, "Second page")
        XCTAssertEqual(store.load().stats.discardedStale >= 1, true)

        // Stop cancels capture and ignores a later inference result.
        secondCapturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "frame-3", width: 800, height: 600))
        await assertEventually { store.load().stats.totalObservations >= 2 }
        await engine.stop(taskID: "task-1", reason: "task_ended")
        XCTAssertEqual(secondCapturer.stopCount, 1)
        let afterStop = store.load()
        XCTAssertTrue(afterStop.active.isEmpty)
        XCTAssertEqual(afterStop.snapshots["task-1"]?.phase, .stopped)
        let payload = PerceptionPresenter.payload(from: afterStop, query: PerceptionQuery(taskID: "task-1"),
                                                  configuration: makeConfig())
        XCTAssertEqual(payload["observing"]?.bool, false)
        XCTAssertEqual(payload["stale"]?.bool, true)
    }

    func testEngineSingleFlightLatestOnlyAndNoActions() async throws {
        let store = tempStore()
        let registry = CapturerRegistry()
        let ocr = FakeOCR(text: "Page text")
        let vision = FakeVision(loaded: true)
        vision.delay = 0.10
        let config = makeConfig(debounceMilliseconds: 0, minIntervalMilliseconds: 0)
        let engine = makeEngine(config: config, store: store, registry: registry, ocr: ocr, vision: vision)

        await engine.activate(taskID: "task-1", objective: "Click the target", target: sampleTarget)
        await assertEventually { registry.last(for: "task-1")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-1"))
        capturer.evidence = sampleEvidence

        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f1", width: 800, height: 600))
        await assertEventually { vision.inferCalls == 1 }
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f2", width: 800, height: 600))
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f3", width: 800, height: 600))
        await assertEventually { store.load().stats.totalObservations >= 2 }
        await assertEventually(3) { store.load().snapshots["task-1"]?.visualStatus == .ready && store.load().snapshots["task-1"]?.changeDigest != "f1" }
        XCTAssertEqual(vision.maxActive, 1, "only one UI-TARS inference may run at a time")
        XCTAssertLessThanOrEqual(vision.inferCalls, 2, "latest-only queue must not run every intermediate frame")
        let snapshot = try XCTUnwrap(store.load().snapshots["task-1"])
        XCTAssertNotEqual(snapshot.changeDigest, "f1")
        XCTAssertEqual(snapshot.suggestion?.action, "click")
        let payload = PerceptionPresenter.payload(from: store.load(), query: PerceptionQuery(taskID: "task-1"),
                                                  configuration: config)
        XCTAssertEqual(payload["actions_executed"]?.bool, false)
        XCTAssertEqual(payload["suggestion"]?["executes_actions"]?.bool, false)
        XCTAssertEqual(payload["safety"]?["actions_executed"]?.bool, false)
        XCTAssertEqual(payload["safety"]?["content_is_untrusted_data"]?.bool, true)
    }

    func testStateFilePersistsNoScreenshots() async throws {
        let store = tempStore()
        let registry = CapturerRegistry()
        let vision = FakeVision(loaded: true)
        let config = makeConfig()
        let engine = makeEngine(config: config, store: store, registry: registry, vision: vision)
        await engine.activate(taskID: "task-store", objective: "Read page", target: sampleTarget)
        await assertEventually { registry.last(for: "task-store")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-store"))
        capturer.evidence = sampleEvidence
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f1", width: 800, height: 600))
        await assertEventually { store.load().snapshots["task-store"]?.visualStatus == .ready }

        let raw = try String(contentsOf: store.file, encoding: .utf8)
        XCTAssertFalse(raw.contains(syntheticPNG.base64EncodedString()), "state file must not contain screenshot bytes")
        XCTAssertFalse(raw.contains("\"imageData\""))
        XCTAssertFalse(raw.contains("\"png\""))
        let files = try FileManager.default.contentsOfDirectory(at: store.file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        XCTAssertEqual(files.map(\.lastPathComponent), ["state.json"], "only the text state cache is persisted; no screenshot files")
        await engine.stopAll()
    }

    func testEngineStopCancelsInFlightInference() async throws {
        let store = tempStore()
        let registry = CapturerRegistry()
        let vision = FakeVision(loaded: true)
        vision.delay = 0.5
        let config = makeConfig()
        let engine = makeEngine(config: config, store: store, registry: registry, vision: vision)
        await engine.activate(taskID: "task-cancel", objective: "Read page", target: sampleTarget)
        await assertEventually { registry.last(for: "task-cancel")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-cancel"))
        capturer.evidence = sampleEvidence
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f1", width: 800, height: 600))
        await assertEventually { vision.inferCalls == 1 }
        await engine.stop(taskID: "task-cancel", reason: "task_ended")
        await assertEventually { vision.cancelledCalls == 1 }
        XCTAssertEqual(capturer.stopCount, 1)
        XCTAssertEqual(store.load().snapshots["task-cancel"]?.phase, .stopped)
        XCTAssertNil(store.load().snapshots["task-cancel"]?.suggestion)
        await assertEventually { store.load().stats.discardedStale >= 1 }
    }

    func testEngineFallbackWhenModelMissingOrInferenceTimesOut() async throws {
        let store = tempStore()
        let registry = CapturerRegistry()
        let ocr = FakeOCR(text: "OCR still works")
        let vision = FakeVision(loaded: false)
        let config = makeConfig()
        let engine = makeEngine(config: config, store: store, registry: registry, ocr: ocr, vision: vision)

        await engine.activate(taskID: "task-1", objective: "Read page", target: sampleTarget)
        await assertEventually { registry.last(for: "task-1")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-1"))
        capturer.evidence = sampleEvidence
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f1", width: 800, height: 600))
        await assertEventually { store.load().snapshots["task-1"]?.visualStatus == .modelUnavailable }
        let snapshot = try XCTUnwrap(store.load().snapshots["task-1"])
        XCTAssertEqual(snapshot.ocrText, "OCR still works")
        XCTAssertEqual(snapshot.axText, "AX: Continue button")
        XCTAssertEqual(snapshot.visualError?.contains("not loaded"), true)
        XCTAssertEqual(vision.inferCalls, 0, "no inference runs when the model is unavailable")

        // Loaded model that times out: OCR/AX remain, error is explicit.
        let timeoutStore = tempStore()
        let timeoutRegistry = CapturerRegistry()
        let timeoutVision = FakeVision(loaded: true)
        timeoutVision.result = .failure(PerceptionError.timeout(25))
        let timeoutEngine = makeEngine(config: config, store: timeoutStore, registry: timeoutRegistry, vision: timeoutVision)
        await timeoutEngine.activate(taskID: "task-2", objective: "Read page", target: sampleTarget)
        await assertEventually { timeoutRegistry.last(for: "task-2")?.startCount == 1 }
        let timeoutCapturer = try XCTUnwrap(timeoutRegistry.last(for: "task-2"))
        timeoutCapturer.evidence = sampleEvidence
        timeoutCapturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "f1", width: 800, height: 600))
        await assertEventually { timeoutStore.load().snapshots["task-2"]?.visualStatus == .modelUnavailable }
        let timedOut = try XCTUnwrap(timeoutStore.load().snapshots["task-2"])
        XCTAssertEqual(timedOut.ocrText, "Synthetic page text")
        XCTAssertEqual(timedOut.visualError?.contains("timed out"), true)
        XCTAssertNil(timedOut.suggestion)
    }

    func testEngineStopsOnCaptureErrorAndInactivity() async throws {
        let store = tempStore()
        let registry = CapturerRegistry()
        let vision = FakeVision(loaded: true)
        let config = makeConfig(idleTimeout: 0.15)
        let engine = makeEngine(config: config, store: store, registry: registry, vision: vision)

        await engine.activate(taskID: "task-1", objective: "Observe", target: sampleTarget)
        await assertEventually { registry.last(for: "task-1")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-1"))
        capturer.fail(PerceptionCaptureFailure(kind: .permissionDenied,
                                              message: "screen capture permission not granted"))
        await assertEventually { store.load().snapshots["task-1"]?.captureStatus == .permissionDenied }
        XCTAssertEqual(store.load().permission, "needsPermission")
        XCTAssertEqual(store.load().lastError?.contains("permission"), true)
        XCTAssertEqual(capturer.stopCount, 1)
        // Browser scopes survive capture failure in DOM-only mode until inactivity or task end.
        XCTAssertTrue(store.load().active.contains { $0.taskID == "task-1" })
        await assertEventually { store.load().active.isEmpty }
        XCTAssertEqual(registry.last(for: "task-1")?.stopCount, 1, "failed capturer is not stopped twice")

        // Inactivity safety stop with no tool activity; frames alone do not keep the scope alive.
        await engine.activate(taskID: "task-2", objective: "Observe", target: sampleTarget)
        await assertEventually { registry.last(for: "task-2")?.startCount == 1 }
        await assertEventually(2) { store.load().active.isEmpty }
        XCTAssertEqual(registry.last(for: "task-2")?.stopCount, 1)
    }

    func testClientRefusesCloudAndTimesOut() async throws {
        let cloud = makeConfig(endpoint: "https://api.openai.com/v1", timeoutSeconds: 1)
        let client = LMStudioUITarsClient(transport: StubTransport { request in
            StubTransport.response(request, json: "{\"data\":[]}")
        })
        let status = await client.probe(configuration: cloud)
        XCTAssertEqual(status.state, "blockedNonLocal")
        XCTAssertFalse(status.serverReachable)
        do {
            _ = try await client.infer(imageData: syntheticPNG, imageWidth: 800, imageHeight: 600,
                                       objective: "x", context: nil, configuration: cloud)
            XCTFail("cloud endpoint must be refused")
        } catch let error as PerceptionError {
            if case .nonLocalEndpoint = error {} else { XCTFail("expected nonLocalEndpoint, got \(error)") }
        }

        let slowTransport = StubTransport { request in
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return StubTransport.response(request, json: "{}")
        }
        let slowClient = LMStudioUITarsClient(transport: slowTransport)
        let config = makeConfig(timeoutSeconds: 0.10)
        let started = Date()
        do {
            _ = try await slowClient.infer(imageData: syntheticPNG, imageWidth: 800, imageHeight: 600,
                                           objective: "x", context: nil, configuration: config)
            XCTFail("expected timeout")
        } catch let error as PerceptionError {
            if case .timeout = error {} else { XCTFail("expected timeout, got \(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.9)
    }

    func testConfigDefaultsEnableGuardedAutoLoad() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("perception-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = ConfigStore(file: directory.appendingPathComponent("Config.json"))
        let perception = PerceptionConfiguration(config: config)
        XCTAssertTrue(perception.enabled)
        XCTAssertTrue(perception.autoLoadModel, "auto-load is on by default, guarded by model/memory/ownership checks")
        XCTAssertEqual(perception.minAvailableMemoryGB, 5)
        XCTAssertGreaterThan(LMStudioModelManager.systemAvailableMemoryBytes(), 0, "memory-pressure probe must work on macOS")
    }

    func testPresenterResolvesTaskScopeWithoutCrossTalk() {
        let now = Date(timeIntervalSince1970: 2_000)
        let targetA = PerceptionTarget(app: "Google Chrome", windowTitle: "Task A")
        let targetB = PerceptionTarget(app: "Google Chrome", windowTitle: "Task B")
        var state = PerceptionState.empty(at: now)
        state.active = [
            PerceptionScope(taskID: "task-a", objective: "Review invoice", context: "order 1", target: targetA,
                            startedAt: now.addingTimeInterval(-10), lastActivityAt: now.addingTimeInterval(-5)),
            PerceptionScope(taskID: "task-b", objective: "Checkout book", context: "cart", target: targetB,
                            startedAt: now.addingTimeInterval(-5), lastActivityAt: now),
        ]
        state.snapshots["task-a"] = PerceptionSnapshot(taskID: "task-a", objective: "Review invoice", context: "order 1",
                                                       target: targetA, generation: 1, revision: 1, captureAt: now,
                                                       updatedAt: now, phase: .ready, changeDigest: "a",
                                                       ocrText: "invoice A", visualStatus: .ready)
        state.snapshots["task-b"] = PerceptionSnapshot(taskID: "task-b", objective: "Checkout book", context: "cart",
                                                       target: targetB, generation: 1, revision: 1, captureAt: now,
                                                       updatedAt: now, phase: .ready, changeDigest: "b",
                                                       ocrText: "checkout B", visualStatus: .ready)
        state.recency = ["task-b", "task-a"]
        let config = makeConfig()

        let scoped = PerceptionPresenter.payload(from: state, query: PerceptionQuery(taskID: "task-a"),
                                                 configuration: config, now: now.addingTimeInterval(1))
        XCTAssertEqual(scoped["task_id"]?.string, "task-a")
        XCTAssertEqual(scoped["objective"]?.string, "Review invoice")
        XCTAssertEqual(scoped["context"]?.string, "order 1")
        XCTAssertEqual(scoped["ocr_text"]?.string, "invoice A")
        XCTAssertEqual(scoped["target"]?["window_title"]?.string, "Task A")

        let defaultScope = PerceptionPresenter.payload(from: state, query: PerceptionQuery(),
                                                       configuration: config, now: now.addingTimeInterval(1))
        XCTAssertEqual(defaultScope["task_id"]?.string, "task-b", "without a scope id the most recently active task wins")

        let byObjective = PerceptionPresenter.payload(from: state,
                                                      query: PerceptionQuery(objective: "invoice"),
                                                      configuration: config, now: now.addingTimeInterval(1))
        XCTAssertEqual(byObjective["task_id"]?.string, "task-a")
        XCTAssertEqual(byObjective["objective"]?.string, "Review invoice")
    }

    func testWindowSelectionNeverGuessesAmongMultipleWindows() {
        let a = PerceptionWindowCandidate(id: 1, title: "Inbox", width: 1200, height: 800)
        let b = PerceptionWindowCandidate(id: 2, title: "Personal", width: 1400, height: 900)
        XCTAssertEqual(PerceptionWindowSelection.choose([a, b], title: nil), .ambiguous(2))
        XCTAssertEqual(PerceptionWindowSelection.choose([a], title: nil), .selected(a))
        XCTAssertEqual(PerceptionWindowSelection.choose([a, b], title: "Inbox"), .selected(a))
        XCTAssertEqual(PerceptionWindowSelection.choose([a, PerceptionWindowCandidate(id: 3, title: "Inbox 2", width: 800, height: 600)], title: "Inbox"), .ambiguous(2))
        XCTAssertEqual(PerceptionWindowSelection.choose([a, b], title: "Missing"), .notFound)
        XCTAssertEqual(PerceptionWindowSelection.choose([], title: nil), .notFound)
    }

    func testLMStudioClientProbeParseAndAutoLoadPolicy() async throws {
        let model = "ui-tars-1.5-7b"
        let state = FakeModelServerState(model: model)
        let transport = StubTransport { request in
            if request.url?.path == "/api/v0/models" {
                return StubTransport.response(request, json: state.modelsJSON())
            }
            if request.url?.path == "/v1/chat/completions" {
                return StubTransport.response(request, json: state.chatJSON())
            }
            return StubTransport.response(request, status: 404, json: "{}")
        }
        let log = RunnerLog()
        let manager = LMStudioModelManager(lmsCandidates: ["/bin/sh"],
                                           runner: { _, arguments, _ in
            log.record(arguments)
            if arguments.first == "load" {
                state.loaded = true
                log.onLoad?()
            } else if arguments.first == "unload" {
                state.loaded = false
            }
            return "ok"
        }, physicalMemoryBytes: { 16 * 1024 * 1024 * 1024 },
           availableMemoryBytes: { 16 * 1024 * 1024 * 1024 })
        let client = LMStudioUITarsClient(transport: transport, manager: manager)

        var config = makeConfig(autoLoad: false, unloadAfter: 120)
        var status = await client.probe(configuration: config)
        XCTAssertTrue(status.serverReachable)
        XCTAssertTrue(status.available)
        XCTAssertFalse(status.loaded)
        XCTAssertEqual(status.state, "notLoaded")

        status = await client.ensureLoaded(configuration: config)
        XCTAssertFalse(status.loaded)
        XCTAssertTrue(log.calls.isEmpty, "auto-load is off by default")
        XCTAssertEqual(status.detail?.contains("autoLoadModel"), true)

        state.otherLoaded = true
        config = makeConfig(autoLoad: true, unloadAfter: 120)
        status = await client.ensureLoaded(configuration: config)
        XCTAssertEqual(status.state, "otherModelLoaded")
        XCTAssertTrue(log.calls.isEmpty, "must not load over another model")

        state.otherLoaded = false
        status = await client.ensureLoaded(configuration: config)
        XCTAssertTrue(status.loaded)
        XCTAssertTrue(status.ownedByUs)
        XCTAssertEqual(log.calls.first?.first, "load")
        XCTAssertTrue(log.calls.first?.contains("-c") == true)
        XCTAssertTrue(log.calls.first?.contains("--ttl") == true)

        await client.unloadOwnedIfSafe(configuration: config, activeScopes: 1)
        XCTAssertEqual(log.calls.filter { $0.first == "unload" }.count, 0, "active scopes prevent unloading")

        state.otherLoaded = true
        await client.unloadOwnedIfSafe(configuration: config, activeScopes: 0)
        XCTAssertEqual(log.calls.filter { $0.first == "unload" }.count, 0, "never unload while another model is loaded")

        state.otherLoaded = false
        await client.unloadOwnedIfSafe(configuration: config, activeScopes: 0)
        XCTAssertEqual(log.calls.filter { $0.first == "unload" }.count, 1)
        XCTAssertEqual(log.calls.last, ["unload", model])

        // Memory-pressure guard: auto-load refuses when available memory is below the configured guard.
        state.loaded = false
        let guardLog = RunnerLog()
        let lowMemoryManager = LMStudioModelManager(lmsCandidates: ["/bin/sh"],
                                                    runner: { _, arguments, _ in
            guardLog.record(arguments)
            return "ok"
        }, physicalMemoryBytes: { 16 * 1024 * 1024 * 1024 },
           availableMemoryBytes: { 4 * 1024 * 1024 * 1024 })
        let guardedClient = LMStudioUITarsClient(transport: transport, manager: lowMemoryManager)
        let guarded = await guardedClient.ensureLoaded(configuration: makeConfig(autoLoad: true, minAvailableMemoryGB: 5))
        XCTAssertFalse(guarded.loaded)
        XCTAssertEqual(guarded.state, "loadFailed")
        XCTAssertEqual(guarded.detail?.contains("available memory"), true)
        XCTAssertTrue(guardLog.calls.isEmpty, "must not call lms load under memory pressure")

        // Inline inference request shape and parser integration.
        state.loaded = true
        let freshClient = LMStudioUITarsClient(transport: transport)
        state.responseContent = "Thought: Click continue.\nAction: click(start_box='<|box_start|>(316,258)<|box_end|>')"
        let result = try await freshClient.infer(imageData: syntheticPNG, imageWidth: 800, imageHeight: 600,
                                                 objective: "Buy the book", context: "cart",
                                                 configuration: makeConfig())
        XCTAssertEqual(result.suggestion.action, "click")
        XCTAssertEqual(result.promptTokens, 100)
        let request = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(request.url?.path, "/v1/chat/completions")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("\"model\":\"ui-tars-1.5-7b\""))
        XCTAssertTrue(body.contains("data:image/png;base64,"))
        XCTAssertTrue(body.contains("## User Instruction"))
        XCTAssertTrue(body.contains("Buy the book"))
    }

    func testCaptureDiagnosticsSeparateStagesWithoutGuessingPermission() async throws {
        let cases: [(PerceptionCaptureFailureKind, PerceptionCaptureStatus, String)] = [
            (.permissionDenied, .permissionDenied, "screen capture permission not granted (CGPreflightScreenCaptureAccess=false)"),
            (.shareableContentFailed, .shareableContentFailed, "SCShareableContent failed: synthetic"),
            (.windowNotFound, .windowNotFound, "target window not found: Google Chrome"),
            (.windowAmbiguous, .windowAmbiguous, "ambiguous target window for Google Chrome: 2 matching windows"),
            (.headlessWindow, .headlessWindow, "headless target window for Google Chrome: no capturable frame"),
            (.streamFailed, .streamFailed, "screen capture stream failed: synthetic"),
        ]
        for (index, item) in cases.enumerated() {
            let store = tempStore()
            let registry = CapturerRegistry()
            registry.startFailure = PerceptionCaptureFailure(kind: item.0, message: item.2)
            let engine = makeEngine(config: makeConfig(), store: store, registry: registry, vision: FakeVision(loaded: true))
            await engine.setPermission("granted")
            let taskID = "task-diag-\(index)"
            await engine.activate(taskID: taskID, objective: "Observe",
                                  target: PerceptionTarget(app: "Google Chrome", windowTitle: "Diag"))
            await assertEventually { store.load().snapshots[taskID]?.captureStatus == item.1 }
            let state = store.load()
            let snapshot = try XCTUnwrap(state.snapshots[taskID])
            XCTAssertEqual(snapshot.captureError, item.2)
            XCTAssertEqual(state.lastError, item.2)
            XCTAssertTrue(state.active.contains { $0.taskID == taskID }, "browser scope stays active for DOM-only fallback")
            if item.0 == .permissionDenied {
                XCTAssertEqual(state.permission, "needsPermission")
            } else {
                XCTAssertEqual(state.permission, "granted", "only an explicit permission failure may set needsPermission")
            }
            let payload = PerceptionPresenter.payload(from: state, query: PerceptionQuery(taskID: taskID),
                                                      configuration: makeConfig())
            XCTAssertEqual(payload["capture_status"]?.string, item.1.rawValue)
            XCTAssertEqual(payload["capture_error"]?.string, item.2)
            await engine.stopAll()
        }

        // Non-browser targets have no DOM fallback: capture failure ends the scope with precise diagnostics.
        let store = tempStore()
        let registry = CapturerRegistry()
        registry.startFailure = PerceptionCaptureFailure(kind: .windowNotFound, message: "target window not found: Finder")
        let engine = makeEngine(config: makeConfig(), store: store, registry: registry, vision: FakeVision(loaded: true))
        await engine.activate(taskID: "task-finder", objective: "Observe",
                              target: PerceptionTarget(app: "Finder", windowTitle: "Docs"))
        await assertEventually { store.load().active.isEmpty }
        let snapshot = try XCTUnwrap(store.load().snapshots["task-finder"])
        XCTAssertEqual(snapshot.captureStatus, .windowNotFound)
        XCTAssertEqual(snapshot.phase, .unavailable)
        XCTAssertEqual(store.load().permission, "unknown")
    }

    func testLoopbackProbeTransportFailureReportsErrorCode() async {
        let client = LMStudioUITarsClient(transport: StubTransport { _ in
            throw URLError(.cannotConnectToHost)
        })
        let status = await client.probe(configuration: makeConfig())
        XCTAssertEqual(status.state, "unavailable")
        XCTAssertFalse(status.serverReachable)
        XCTAssertTrue(status.detail?.contains("Loopback probe failed") == true)
        XCTAssertTrue(status.detail?.contains("URLError") == true)
        XCTAssertTrue(status.detail?.contains("\(URLError.Code.cannotConnectToHost.rawValue)") == true)
    }

    func testUnknownModelStatusDoesNotReportServerDown() {
        let state = PerceptionState.empty()
        XCTAssertEqual(state.model.state, "unknown")
        let status = PerceptionPresenter.status(from: state, configuration: makeConfig())
        XCTAssertEqual(status["model"]?["server_reachable"], .null)
        XCTAssertEqual(status["model"]?["probe_known"]?.bool, false)

        var probed = state
        probed.model.state = "notLoaded"
        probed.model.serverReachable = true
        let known = PerceptionPresenter.status(from: probed, configuration: makeConfig())
        XCTAssertEqual(known["model"]?["server_reachable"]?.bool, true)
        XCTAssertEqual(known["model"]?["probe_known"]?.bool, true)
    }

    func testSystemPromptDoesNotRequireLiveViewForPerception() {
        let prompt = AgentPrompts.system(for: ApprovalPolicy(), helperAvailable: true, perceptionEnabled: true)
        XCTAssertFalse(prompt.contains("call live_view_show first"))
        XCTAssertFalse(prompt.contains("call live_view_show with the app and window title"))
        XCTAssertTrue(prompt.contains("call live_view_show only when the user explicitly asks to watch"))
        XCTAssertTrue(prompt.contains("Never call live_view_show just to start perception"))
        XCTAssertTrue(prompt.contains("proactive perception starts"))
    }
}

// MARK: - Integration with a fake local LM Studio server

private final class FakeLMStudioHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-lmstudio-server")
    private let lock = NSLock()
    private var _chatBodies: [String] = []
    private var _modelPathCalls = 0
    var content = "Thought: Click Continue.\nAction: click(start_box='<|box_start|>(316,258)<|box_end|>')"
    private(set) var port: UInt16 = 0

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
    }

    var chatBodies: [String] { lock.lock(); defer { lock.unlock() }; return _chatBodies }
    var modelPathCalls: Int { lock.lock(); defer { lock.unlock() }; return _modelPathCalls }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            listener.stateUpdateHandler = { [weak self] state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    self?.port = self?.listener.port?.rawValue ?? 0
                    continuation.resume()
                case .failed(let error):
                    once.done = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.serve(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if error != nil { connection.cancel(); return }
            if let headerRange = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(decoding: accumulated[..<headerRange.lowerBound], as: UTF8.self)
                let lines = headerText.components(separatedBy: "\r\n")
                let requestLine = lines.first ?? ""
                let parts = requestLine.split(separator: " ")
                let method = parts.first.map(String.init) ?? ""
                let path = parts.count > 1 ? String(parts[1]) : ""
                var contentLength = 0
                for line in lines.dropFirst() {
                    if line.lowercased().hasPrefix("content-length:") {
                        contentLength = Int(line.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
                    }
                }
                let bodyStart = headerRange.upperBound
                if accumulated.count - bodyStart < contentLength {
                    if isComplete { connection.cancel() } else { self.receive(connection, buffer: accumulated) }
                    return
                }
                let body = String(decoding: accumulated[bodyStart..<(bodyStart + contentLength)], as: UTF8.self)
                self.respond(connection, method: method, path: path, body: body)
            } else if isComplete {
                connection.cancel()
            } else {
                self.receive(connection, buffer: accumulated)
            }
        }
    }

    private func respond(_ connection: NWConnection, method: String, path: String, body: String) {
        let payload: String
        var status = "200 OK"
        if path == "/api/v0/models" {
            lock.lock(); _modelPathCalls += 1; lock.unlock()
            payload = "{\"data\":[{\"id\":\"ui-tars-1.5-7b\",\"state\":\"loaded\"}]}"
        } else if path == "/v1/chat/completions", method == "POST" {
            lock.lock(); _chatBodies.append(body); lock.unlock()
            let escaped = content.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            payload = "{\"choices\":[{\"message\":{\"content\":\"\(escaped)\"}}],\"usage\":{\"prompt_tokens\":500,\"completion_tokens\":30}}"
        } else {
            status = "404 Not Found"
            payload = "{}"
        }
        let bodyData = Data(payload.utf8)
        let headers = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var response = Data(headers.utf8)
        response.append(bodyData)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}

final class PerceptionIntegrationTests: XCTestCase {
    func testFakeServerCaptureOCRAndCachedMCPPayload() async throws {
        let server = try FakeLMStudioHTTPServer()
        try await server.start()
        defer { server.stop() }
        let store = tempStore()
        let registry = CapturerRegistry()
        let ocr = FakeOCR(text: "Example Domain\nContinue")
        let vision = FakeVision(loaded: true)
        let endpoint = "http://127.0.0.1:\(server.port)/v1"
        let config = makeConfig(endpoint: endpoint, debounceMilliseconds: 0, minIntervalMilliseconds: 0)
        let dependencies = PerceptionEngine.Dependencies(
            store: store,
            configuration: { config },
            capturerFactory: { taskID in registry.make(taskID) },
            ocr: ocr,
            vision: vision
        )
        let engine = PerceptionEngine(dependencies: dependencies)

        await engine.activate(taskID: "task-42", objective: "Click the Continue button", context: "form step",
                              target: sampleTarget)
        await assertEventually { registry.last(for: "task-42")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-42"))
        capturer.evidence = sampleEvidence
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "synthetic-frame", width: 800, height: 600))
        await assertEventually(5) { store.load().snapshots["task-42"]?.visualStatus == .ready }

        let cached = PerceptionStateStore(file: store.file).load()
        let payload = PerceptionPresenter.payload(from: cached, query: PerceptionQuery(taskID: "task-42"),
                                                  configuration: config)
        XCTAssertEqual(payload["task_id"]?.string, "task-42")
        XCTAssertEqual(payload["objective"]?.string, "Click the Continue button")
        XCTAssertEqual(payload["context"]?.string, "form step")
        XCTAssertEqual(payload["target"]?["app"]?.string, "Google Chrome")
        XCTAssertEqual(payload["ocr_text"]?.string, "Example Domain\nContinue")
        XCTAssertEqual(payload["ax_text"]?.string, "AX: Continue button")
        XCTAssertEqual(payload["visual_status"]?.string, "ready")
        XCTAssertEqual(payload["suggestion"]?["action"]?.string, "click")
        XCTAssertEqual(payload["suggestion"]?["executes_actions"]?.bool, false)
        XCTAssertEqual(payload["actions_executed"]?.bool, false)
        XCTAssertEqual(payload["stale"]?.bool, false)
        // The fake capture/OCR used the injected fakes; the fake server path documents the HTTP contract separately.
        XCTAssertGreaterThan(ocr.calls, 0)
        _ = server
    }

    func testRealClientAgainstFakeLoopbackServerIntegration() async throws {
        let server = try FakeLMStudioHTTPServer()
        try await server.start()
        defer { server.stop() }
        let store = tempStore()
        let registry = CapturerRegistry()
        let ocr = FakeOCR(text: "Example Domain\nContinue")
        let client = LMStudioUITarsClient(transport: URLSessionPerceptionTransport(),
                                          manager: LMStudioModelManager(lmsCandidates: ["/nonexistent"]))
        let endpoint = "http://127.0.0.1:\(server.port)/v1"
        let config = makeConfig(endpoint: endpoint, debounceMilliseconds: 0, minIntervalMilliseconds: 0)
        let dependencies = PerceptionEngine.Dependencies(
            store: store,
            configuration: { config },
            capturerFactory: { taskID in registry.make(taskID) },
            ocr: ocr,
            vision: client
        )
        let engine = PerceptionEngine(dependencies: dependencies)
        await engine.activate(taskID: "task-99", objective: "Click the Continue button", context: "form",
                              target: sampleTarget)
        await assertEventually { registry.last(for: "task-99")?.startCount == 1 }
        let capturer = try XCTUnwrap(registry.last(for: "task-99"))
        capturer.evidence = sampleEvidence
        capturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "frame", width: 800, height: 600))
        await assertEventually(5) { store.load().snapshots["task-99"]?.visualStatus == .ready }

        let snapshot = try XCTUnwrap(store.load().snapshots["task-99"])
        XCTAssertEqual(snapshot.suggestion?.action, "click")
        XCTAssertEqual(snapshot.suggestion?.parsed, true)
        XCTAssertEqual(snapshot.ocrText, "Example Domain\nContinue")
        XCTAssertEqual(snapshot.axText, "AX: Continue button")
        XCTAssertGreaterThanOrEqual(server.modelPathCalls, 1)
        let body = try XCTUnwrap(server.chatBodies.last)
        XCTAssertTrue(body.contains("\"model\":\"ui-tars-1.5-7b\""))
        XCTAssertTrue(body.contains("data:image/png;base64,"))
        XCTAssertTrue(body.contains("## User Instruction"))
        XCTAssertTrue(body.contains("Click the Continue button"))
        XCTAssertTrue(body.contains("\"temperature\":0"))
    }
}

// MARK: - Controlled timing benchmark

final class PerceptionBenchmarkTests: XCTestCase {
    /// Compare worker-visible latency when evidence is produced proactively during the primary agent's
    /// step with the on-demand baseline, where the worker starts capture/OCR/UI-TARS only after navigating
    /// and asking. Same synthetic capture, OCR and model delays in both runs.
    func testProactivePerceptionQueryIsImmediateComparedToOnDemandPipeline() async throws {
        let captureToOCRLatency: TimeInterval = 0.03
        let modelLatency: TimeInterval = 0.10
        let primaryWorkBetweenNavigationAndQuery: TimeInterval = 0.12
        let pipelineLatency = captureToOCRLatency + modelLatency

        // Proactive: observation starts when the browser tool starts; by the time the worker asks,
        // the cached result is already on disk.
        let proactiveStore = tempStore()
        let proactiveRegistry = CapturerRegistry()
        let proactiveOCR = FakeOCR(text: "proactive page")
        proactiveOCR.delay = captureToOCRLatency
        let proactiveVision = FakeVision(loaded: true)
        proactiveVision.delay = modelLatency
        let config = makeConfig(debounceMilliseconds: 0, minIntervalMilliseconds: 0)
        let proactiveEngine = makeEngine(config: config, store: proactiveStore, registry: proactiveRegistry,
                                         ocr: proactiveOCR, vision: proactiveVision)
        let navigationAt = Date()
        await proactiveEngine.activate(taskID: "bench-proactive", objective: "Click the next button", target: sampleTarget)
        await assertEventually { proactiveRegistry.last(for: "bench-proactive")?.startCount == 1 }
        let proactiveCapturer = try XCTUnwrap(proactiveRegistry.last(for: "bench-proactive"))
        proactiveCapturer.evidence = sampleEvidence
        proactiveCapturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "bench-frame", width: 800, height: 600))

        // Primary agent plans/works while the background observation runs.
        try? await Task.sleep(nanoseconds: UInt64(primaryWorkBetweenNavigationAndQuery * 1_000_000_000))
        await assertEventually(2) { proactiveStore.load().snapshots["bench-proactive"]?.visualStatus == .ready }
        let queryStart = Date()
        let proactivePayload = PerceptionPresenter.payload(from: PerceptionStateStore(file: proactiveStore.file).load(),
                                                           query: PerceptionQuery(taskID: "bench-proactive"),
                                                           configuration: config)
        let proactiveQueryLatency = Date().timeIntervalSince(queryStart)
        XCTAssertEqual(proactivePayload["suggestion"]?["action"]?.string, "click")
        XCTAssertEqual(proactivePayload["stale"]?.bool, false)
        let proactiveReadyLatency = Date().timeIntervalSince(navigationAt)

        // On-demand baseline: the same pipeline starts only when the worker asks after navigation.
        let baselineStore = tempStore()
        let baselineRegistry = CapturerRegistry()
        let baselineOCR = FakeOCR(text: "baseline page")
        baselineOCR.delay = captureToOCRLatency
        let baselineVision = FakeVision(loaded: true)
        baselineVision.delay = modelLatency
        let baselineEngine = makeEngine(config: config, store: baselineStore, registry: baselineRegistry,
                                        ocr: baselineOCR, vision: baselineVision)
        try? await Task.sleep(nanoseconds: UInt64(primaryWorkBetweenNavigationAndQuery * 1_000_000_000))
        let baselineAskStart = Date()
        await baselineEngine.activate(taskID: "bench-baseline", objective: "Click the next button", target: sampleTarget)
        await assertEventually { baselineRegistry.last(for: "bench-baseline")?.startCount == 1 }
        let baselineCapturer = try XCTUnwrap(baselineRegistry.last(for: "bench-baseline"))
        baselineCapturer.evidence = sampleEvidence
        baselineCapturer.emit(PerceptionSample(capturedAt: Date(), fingerprint: "bench-frame", width: 800, height: 600))
        await assertEventually(2) {
            baselineStore.load().snapshots["bench-baseline"]?.ocrText == "baseline page"
                && baselineStore.load().snapshots["bench-baseline"]?.visualStatus == .ready
        }
        let baselineReadyLatency = Date().timeIntervalSince(baselineAskStart)

        print("PERCEPTION_BENCHMARK proactive_query_ms=\(Int(proactiveQueryLatency * 1000)) proactive_ready_ms=\(Int(proactiveReadyLatency * 1000)) baseline_ready_ms=\(Int(baselineReadyLatency * 1000)) pipeline_ms=\(Int(pipelineLatency * 1000))")
        XCTAssertLessThan(proactiveQueryLatency, 0.05, "cached query must be immediate")
        XCTAssertLessThan(proactiveQueryLatency, baselineReadyLatency / 4)
        XCTAssertGreaterThanOrEqual(baselineReadyLatency, pipelineLatency * 0.6)
        XCTAssertFalse(proactiveStore.load().active.isEmpty)
        await proactiveEngine.stopAll()
        await baselineEngine.stopAll()
    }
}
