import AppKit
import ApplicationServices
import AssistantCore
import CoreMedia
import ImageIO
import Observation
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox
import Vision

/// App-side owner of proactive perception. It wires the testable `PerceptionEngine` to
/// ScreenCaptureKit (one authorized window only), Vision OCR, AX structured text and local LM Studio UI-TARS.
/// Everything is asynchronous: navigation and planning never wait for perception.
@MainActor @Observable
final class PerceptionService {
    static let shared = PerceptionService()

    private final class Relay: @unchecked Sendable {
        weak var service: PerceptionService?
    }

    private let store: PerceptionStateStore
    private let engine: PerceptionEngine
    private let relay: Relay
    private(set) var statusLine: String = ""
    private(set) var latestState: PerceptionState = PerceptionState.empty()

    private init() {
        let store = PerceptionStateStore()
        self.store = store
        let relay = Relay()
        self.relay = relay
        let configurationProvider: @Sendable () -> PerceptionConfiguration = {
            PerceptionConfiguration(config: ConfigStore())
        }
        let client = LMStudioUITarsClient(manager: LMStudioModelManager())
        let dependencies = PerceptionEngine.Dependencies(
            store: store,
            configuration: configurationProvider,
            capturerFactory: { taskID in WindowPerceptionCapturer(taskID: taskID) },
            ocr: VisionPerceptionOCR(),
            vision: client,
            dom: OMPBrowserRelayDOMProbe(),
            onChange: { state in
                Task { @MainActor in
                    relay.service?.receive(state)
                }
            }
        )
        self.engine = PerceptionEngine(dependencies: dependencies)
        self.latestState = store.load()
        self.statusLine = PerceptionPresenter.statusLine(from: latestState,
                                                         configuration: configurationProvider())
        relay.service = self
    }

    private func receive(_ state: PerceptionState) {
        latestState = state
        let config = PerceptionConfiguration(config: ConfigStore())
        statusLine = PerceptionPresenter.statusLine(from: state, configuration: config)
    }

    /// Called by AgentSession tool events and by the manual live-view URL provider.
    func handle(_ signal: PerceptionToolSignal) {
        let config = PerceptionConfiguration(config: ConfigStore())
        guard config.enabled else { return }
        let screenPermission = CGPreflightScreenCaptureAccess() ? "granted" : "needsPermission"
        let browserEvent = signal.target != nil || signal.toolName != nil
        switch signal.kind {
        case .started, .refresh:
            if let target = signal.target {
                Task {
                    await engine.setPermission(screenPermission)
                    await engine.activate(taskID: signal.taskID, objective: signal.objective,
                                          context: signal.context, target: target)
                }
            } else {
                Task {
                    await engine.setPermission(screenPermission)
                    await engine.touch(taskID: signal.taskID, objective: signal.objective,
                                       context: signal.context, refreshDOM: browserEvent)
                }
            }
        case .completed:
            Task {
                await engine.setPermission(screenPermission)
                await engine.touch(taskID: signal.taskID, objective: signal.objective,
                                   context: signal.context, target: signal.target, refreshDOM: browserEvent)
            }
        case .ended:
            Task { await engine.stop(taskID: signal.taskID, reason: "task_ended") }
        case .cancelled:
            Task { await engine.stop(taskID: signal.taskID, reason: "task_cancelled") }
        }
    }

    /// Direct `live_view_show` calls (not through a worker session) still get scoped observation,
    /// but only for the explicitly named app/window and stopped when the live view closes.
    @discardableResult
    func activateManual(taskID: String?, app: String, windowTitle: String?, caption: String, objective: String?) -> String {
        let scopedID = (taskID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? taskID! : "live-view"
        let config = PerceptionConfiguration(config: ConfigStore())
        guard config.enabled else { return scopedID }
        let target = PerceptionTarget(app: app, windowTitle: windowTitle)
        let goal: String
        if let objective, !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            goal = objective
        } else if !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            goal = caption
        } else {
            goal = "Observe and operate \(app)"
        }
        Task {
            await engine.setPermission(CGPreflightScreenCaptureAccess() ? "granted" : "needsPermission")
            await engine.activate(taskID: scopedID, objective: String(goal.prefix(2000)),
                                  context: caption.isEmpty ? nil : caption, target: target)
        }
        return scopedID
    }

    func stop(taskID: String) {
        Task { await engine.stop(taskID: taskID, reason: "stopped") }
    }

    func stopAll(reason: String = "stopped") {
        Task { await engine.stopAll(reason: reason) }
    }

    func configurationChanged() {
        Task { await engine.configurationChanged() }
        let config = PerceptionConfiguration(config: ConfigStore())
        statusLine = PerceptionPresenter.statusLine(from: store.load(), configuration: config)
    }

    func refreshStatus() {
        Task {
            let config = PerceptionConfiguration(config: ConfigStore())
            let state = await engine.refreshModelStatus()
            _ = state
            let latest = store.load()
            await MainActor.run {
                self.latestState = latest
                self.statusLine = PerceptionPresenter.statusLine(from: latest, configuration: config)
            }
        }
    }
}

// MARK: - ScreenCaptureKit + AX capture (target window only)

enum WindowLookupFailure: LocalizedError, Equatable {
    case shareableContentFailed(String)
    case notFound(String, String?)
    case ambiguous(String, Int)
    case headless(String)

    var errorDescription: String? {
        switch self {
        case .shareableContentFailed(let detail):
            return "SCShareableContent failed: \(detail)"
        case .notFound(let app, let title):
            let suffix = title.flatMap { $0.isEmpty ? nil : " matching \"\($0)\"" } ?? ""
            return "target window not found: \(app)\(suffix)"
        case .ambiguous(let app, let count):
            return "ambiguous target window for \(app): \(count) matching windows; pass a unique window title. Refusing to capture a possibly personal window."
        case .headless(let app):
            return "headless target window for \(app): matching window has no capturable frame"
        }
    }

    func asCaptureFailure() -> PerceptionCaptureFailure {
        switch self {
        case .shareableContentFailed(let detail):
            return PerceptionCaptureFailure(kind: .shareableContentFailed, message: errorDescription ?? detail, detail: detail)
        case .notFound:
            return PerceptionCaptureFailure(kind: .windowNotFound, message: errorDescription ?? "target window not found")
        case .ambiguous:
            return PerceptionCaptureFailure(kind: .windowAmbiguous, message: errorDescription ?? "ambiguous target window")
        case .headless:
            return PerceptionCaptureFailure(kind: .headlessWindow, message: errorDescription ?? "headless target window")
        }
    }
}

final class WindowPerceptionCapturer: PerceptionCapturing, @unchecked Sendable {
    private let taskID: String
    private let lock = NSLock()
    private var session: WindowCaptureSession?

    init(taskID: String) {
        self.taskID = taskID
    }

    func start(target: PerceptionTarget, intervalMilliseconds: Int,
               onSample: @escaping @Sendable (PerceptionSample) -> Void,
               onError: @escaping @Sendable (PerceptionCaptureFailure) -> Void) async -> PerceptionCaptureFailure? {
        await stop()
        guard CGPreflightScreenCaptureAccess() else {
            return PerceptionCaptureFailure(kind: .permissionDenied,
                                            message: "screen capture permission not granted (CGPreflightScreenCaptureAccess=false)")
        }
        let window: SCWindow
        do {
            window = try await Self.findWindow(app: target.app, title: target.windowTitle)
        } catch let failure as WindowLookupFailure {
            return failure.asCaptureFailure()
        } catch {
            return PerceptionCaptureFailure(kind: .streamFailed,
                                            message: "screen capture failed: \(error.localizedDescription)")
        }
        guard window.frame.width > 0, window.frame.height > 0 else {
            return PerceptionCaptureFailure(kind: .headlessWindow,
                                            message: "headless target window: zero-size frame")
        }
        let capture = WindowCaptureSession(target: target, window: window, onSample: onSample, onError: onError)
        do {
            try await capture.start(intervalMilliseconds: intervalMilliseconds)
        } catch {
            await capture.stop()
            let ns = error as NSError
            return PerceptionCaptureFailure(
                kind: .streamFailed,
                message: "screen capture stream failed: \(error.localizedDescription) [\(ns.domain) \(ns.code)]")
        }
        lock.lock()
        session = capture
        lock.unlock()
        return nil
    }

    func stop() async {
        lock.lock()
        let current = session
        session = nil
        lock.unlock()
        await current?.stop()
    }

    func latestEvidence() async -> PerceptionEvidence? {
        lock.lock()
        let current = session
        lock.unlock()
        return await current?.latestEvidence()
    }

    private static func findWindow(app: String, title: String?) async throws -> SCWindow {
        let needle = app.lowercased()
        var sawShareableContent = false
        var sawHeadlessCandidate = false
        var lastShareableError: Error?
        for attempt in 0..<5 {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                sawShareableContent = true
                let appWindows = content.windows.filter { window in
                    let owner = window.owningApplication
                    return (owner?.applicationName.lowercased().contains(needle) ?? false)
                        || (owner?.bundleIdentifier.lowercased().contains(needle) ?? false)
                }
                let matches = appWindows.filter { window in
                    window.windowLayer == 0 && window.frame.width > 120 && window.frame.height > 80
                }
                if !matches.isEmpty {
                    let candidates = matches.enumerated().map { index, window in
                        PerceptionWindowCandidate(id: UInt32(index), title: window.title ?? "",
                                                  width: Double(window.frame.width), height: Double(window.frame.height))
                    }
                    switch PerceptionWindowSelection.choose(candidates, title: title) {
                    case .selected(let selected):
                        return matches[Int(selected.id)]
                    case .ambiguous(let count):
                        throw WindowLookupFailure.ambiguous(app, count)
                    case .notFound:
                        break
                    }
                } else if appWindows.contains(where: {
                    $0.windowLayer == 0 && ($0.frame.width <= 0 || $0.frame.height <= 0)
                }) {
                    sawHeadlessCandidate = true
                }
            } catch let failure as WindowLookupFailure {
                throw failure
            } catch {
                lastShareableError = error
            }
            if attempt < 4 { try? await Task.sleep(nanoseconds: 400_000_000) }
        }
        if !sawShareableContent, let lastShareableError {
            throw WindowLookupFailure.shareableContentFailed(lastShareableError.localizedDescription)
        }
        if sawHeadlessCandidate {
            throw WindowLookupFailure.headless(app)
        }
        throw WindowLookupFailure.notFound(app, title)
    }
}

/// Captures exactly one SCWindow and keeps only the latest pixel buffer.
final class WindowCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let target: PerceptionTarget
    private let window: SCWindow
    private let onSample: @Sendable (PerceptionSample) -> Void
    private let onError: @Sendable (PerceptionCaptureFailure) -> Void
    private let queue = DispatchQueue(label: "mac-assistant.perception.capture", qos: .utility)
    private let stateLock = NSLock()
    private var stream: SCStream?
    private var latestBuffer: CVPixelBuffer?
    private var latestWidth = 0
    private var latestHeight = 0
    private var latestAt = Date()
    private var stopped = false

    init(target: PerceptionTarget, window: SCWindow,
         onSample: @escaping @Sendable (PerceptionSample) -> Void,
         onError: @escaping @Sendable (PerceptionCaptureFailure) -> Void) {
        self.target = target
        self.window = window
        self.onSample = onSample
        self.onError = onError
    }

    func start(intervalMilliseconds: Int) async throws {
        let configuration = SCStreamConfiguration()
        let rawWidth = window.frame.width * 2
        let width = max(320, min(1024, Int(rawWidth.rounded())))
        let height = max(200, Int((Double(width) * Double(window.frame.height) / max(1, Double(window.frame.width))).rounded()))
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: CMTimeValue(max(200, intervalMilliseconds)), timescale: 1000)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.queueDepth = 1
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        stateLock.lock()
        self.stream = stream
        stateLock.unlock()
    }

    func stop() async {
        stateLock.lock()
        stopped = true
        let stream = self.stream
        self.stream = nil
        latestBuffer = nil
        stateLock.unlock()
        if let stream { try? await stream.stopCapture() }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let ns = error as NSError
        onError(PerceptionCaptureFailure(
            kind: .streamFailed,
            message: "screen capture stream stopped: \(error.localizedDescription) [\(ns.domain) \(ns.code)]"))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard let fingerprint = Self.fingerprint(pixelBuffer) else { return }
        let now = Date()
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        latestBuffer = pixelBuffer
        latestWidth = width
        latestHeight = height
        latestAt = now
        stateLock.unlock()
        onSample(PerceptionSample(capturedAt: now, fingerprint: fingerprint, width: width, height: height,
                                  pageTitle: target.windowTitle, url: target.url))
    }

    func latestEvidence() async -> PerceptionEvidence? {
        stateLock.lock()
        let buffer = latestBuffer
        let width = latestWidth
        let height = latestHeight
        let capturedAt = latestAt
        stateLock.unlock()
        guard let buffer else { return nil }
        let data = Self.pngData(from: buffer)
        let target = self.target
        let windowTitle = target.windowTitle
        let ax = await Task.detached(priority: .utility) {
            PerceptionAXCollector.collect(target: target)
        }.value
        return PerceptionEvidence(capturedAt: capturedAt, width: width, height: height, imageData: data,
                                  axText: ax.text, pageTitle: ax.pageTitle ?? windowTitle, url: ax.url ?? target.url)
    }

    /// Tiny 32x20 grayscale grid; cheap and deterministic, and no image is retained for unchanged frames.
    private static func fingerprint(_ pixelBuffer: CVPixelBuffer) -> String? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }
        let pointer = base.assumingMemoryBound(to: UInt8.self)
        let gridWidth = 32, gridHeight = 20
        var gray = [UInt8]()
        gray.reserveCapacity(gridWidth * gridHeight)
        for gridY in 0..<gridHeight {
            let y = min(height - 1, (gridY * height + height / 2) / gridHeight)
            let row = pointer + y * bytesPerRow
            for gridX in 0..<gridWidth {
                let x = min(width - 1, (gridX * width + width / 2) / gridWidth)
                let offset = x * 4
                let blue = Double(row[offset])
                let green = Double(row[offset + 1])
                let red = Double(row[offset + 2])
                gray.append(UInt8(max(0, min(255, (0.114 * blue + 0.587 * green + 0.299 * red).rounded()))))
            }
        }
        return PerceptionFingerprint.hash(grayscale: gray)
    }

    private static func pngData(from pixelBuffer: CVPixelBuffer) -> Data? {
        var image: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &image)
        guard status == noErr, let image else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

// MARK: - Accessibility structured text (bounded, no secure fields)

struct PerceptionAXEvidence: Sendable {
    var text: String?
    var pageTitle: String?
    var url: String?
}

enum PerceptionAXCollector {
    private static let maxNodes = 400
    private static let maxDepth = 8
    private static let maxCharacters = 6000

    static func collect(target: PerceptionTarget) -> PerceptionAXEvidence {
        guard AXIsProcessTrusted() else { return PerceptionAXEvidence() }
        let needle = target.app.lowercased()
        guard let app = NSWorkspace.shared.runningApplications.first(where: { running in
            (running.localizedName?.lowercased().contains(needle) ?? false)
                || (running.bundleIdentifier?.lowercased().contains(needle) ?? false)
        }) else { return PerceptionAXEvidence() }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        let windows = elementArray(appElement, attribute: kAXWindowsAttribute as CFString)
        guard !windows.isEmpty else { return PerceptionAXEvidence() }

        let window: AXUIElement
        if let title = target.windowTitle, !title.isEmpty,
           let matching = windows.first(where: { (stringAttribute($0, attribute: kAXTitleAttribute as CFString) ?? "").localizedCaseInsensitiveContains(title) }) {
            window = matching
        } else {
            window = windows[0]
        }

        var lines: [String] = []
        var seen = Set<String>()
        var total = 0
        var nodes = 0
        var pageTitle: String? = stringAttribute(window, attribute: kAXTitleAttribute as CFString)
        var url: String?

        func addLine(_ line: String) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let bounded = String(trimmed.prefix(240))
            guard seen.insert(bounded).inserted else { return }
            let addition = bounded.count + 1
            guard total + addition <= maxCharacters else { return }
            lines.append(bounded)
            total += addition
        }

        func walk(_ element: AXUIElement, depth: Int) {
            guard depth <= maxDepth, nodes < maxNodes, total < maxCharacters else { return }
            nodes += 1
            let role = stringAttribute(element, attribute: kAXRoleAttribute as CFString) ?? ""
            let subrole = stringAttribute(element, attribute: kAXSubroleAttribute as CFString) ?? ""
            let title = stringAttribute(element, attribute: kAXTitleAttribute as CFString) ?? ""
            let description = stringAttribute(element, attribute: kAXDescriptionAttribute as CFString) ?? ""
            // Secure fields never expose their value into perception/model context.
            let secret = role == "AXSecureTextField" || subrole == "AXSecureTextField"
            let value = secret ? "" : (stringAttribute(element, attribute: kAXValueAttribute as CFString) ?? "")
            if role == "AXWebArea" {
                if pageTitle == nil || pageTitle?.isEmpty == true, !title.isEmpty { pageTitle = title }
                if let axURL = stringAttribute(element, attribute: "AXURL" as CFString), !axURL.isEmpty { url = axURL }
            }
            if !secret {
                let parts = [role, title, description, value].filter { !$0.isEmpty }
                if parts.count > 1 || (role == "AXStaticText" && !value.isEmpty) {
                    addLine(parts.joined(separator: " · "))
                }
            }
            let children = elementArray(element, attribute: kAXChildrenAttribute as CFString)
            for child in children { walk(child, depth: depth + 1) }
        }
        walk(window, depth: 0)
        return PerceptionAXEvidence(text: lines.isEmpty ? nil : lines.joined(separator: "\n"),
                                    pageTitle: pageTitle?.isEmpty == true ? nil : pageTitle, url: url)
    }

    private static func copyAttribute(_ element: AXUIElement, attribute: CFString) -> AnyObject? {
        var value: AnyObject?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success else { return nil }
        return value
    }

    private static func stringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        copyAttribute(element, attribute: attribute) as? String
    }

    private static func elementArray(_ element: AXUIElement, attribute: CFString) -> [AXUIElement] {
        guard let value = copyAttribute(element, attribute: attribute) else { return [] }
        if let array = value as? [AXUIElement] { return array }
        if let anyArray = value as? [AnyObject] { return anyArray.compactMap(asAXElement) }
        return []
    }

    private static func asAXElement(_ value: AnyObject) -> AXUIElement? {
        let cfValue = value as CFTypeRef
        guard CFGetTypeID(cfValue) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(cfValue, to: AXUIElement.self)
    }
}

// MARK: - Deterministic Vision OCR

struct VisionPerceptionOCR: PerceptionOCR {
    func recognize(imageData: Data) async throws -> PerceptionOCRResult {
        try await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw PerceptionError.badResponse("OCR could not decode the captured image.")
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([request])
            let observations = request.results ?? []
            var lines: [String] = []
            var confidenceTotal = 0.0
            var confidenceCount = 0
            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let line = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }
                lines.append(line)
                confidenceTotal += Double(candidate.confidence)
                confidenceCount += 1
            }
            return PerceptionOCRResult(text: lines.joined(separator: "\n"),
                                        confidence: confidenceCount > 0 ? confidenceTotal / Double(confidenceCount) : 0)
        }.value
    }
}
