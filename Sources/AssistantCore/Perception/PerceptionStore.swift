import Foundation

/// Shared, file-backed perception cache. The app writes it atomically; the MCP helper reads it
/// synchronously, so `perception_get` returns cached evidence without waiting for capture or UI-TARS.
public final class PerceptionStateStore: @unchecked Sendable {
    public let file: URL
    private let lock = NSLock()

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/Perception/state.json")
    }

    public init(file: URL = PerceptionStateStore.defaultFile) {
        self.file = file
    }

    public func load() -> PerceptionState {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked()
    }

    public func save(_ state: PerceptionState) {
        lock.lock()
        defer { lock.unlock() }
        saveUnlocked(state)
    }

    @discardableResult
    public func update(_ body: (inout PerceptionState) -> Void) -> PerceptionState {
        lock.lock()
        defer { lock.unlock() }
        var state = loadUnlocked()
        body(&state)
        saveUnlocked(state)
        return state
    }

    private func loadUnlocked() -> PerceptionState {
        guard let data = try? Data(contentsOf: file),
              let state = try? JSONDecoder().decode(PerceptionState.self, from: data) else {
            return PerceptionState.empty()
        }
        return state
    }

    private func saveUnlocked(_ state: PerceptionState) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(state)
            try data.write(to: file, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            // The cache is advisory: failing to persist must never crash the agent or block navigation.
        }
    }
}

public struct PerceptionOCRResult: Equatable, Sendable {
    public var text: String
    public var confidence: Double

    public init(text: String, confidence: Double = 0) {
        self.text = text
        self.confidence = confidence
    }
}

public protocol PerceptionOCR: Sendable {
    func recognize(imageData: Data) async throws -> PerceptionOCRResult
}

public struct NoopPerceptionOCR: PerceptionOCR {
    public init() {}
    public func recognize(imageData: Data) async throws -> PerceptionOCRResult {
        PerceptionOCRResult(text: "", confidence: 0)
    }
}

public struct PerceptionSample: Equatable, Sendable {
    public var capturedAt: Date
    public var fingerprint: String
    public var width: Int
    public var height: Int
    public var pageTitle: String?
    public var url: String?

    public init(capturedAt: Date, fingerprint: String, width: Int, height: Int,
                pageTitle: String? = nil, url: String? = nil) {
        self.capturedAt = capturedAt
        self.fingerprint = fingerprint
        self.width = width
        self.height = height
        self.pageTitle = pageTitle
        self.url = url
    }
}

public struct PerceptionEvidence: Equatable, Sendable {
    public var capturedAt: Date
    public var width: Int
    public var height: Int
    public var imageData: Data?
    public var axText: String?
    public var pageTitle: String?
    public var url: String?

    public init(capturedAt: Date, width: Int, height: Int, imageData: Data? = nil,
                axText: String? = nil, pageTitle: String? = nil, url: String? = nil) {
        self.capturedAt = capturedAt
        self.width = width
        self.height = height
        self.imageData = imageData
        self.axText = axText
        self.pageTitle = pageTitle
        self.url = url
    }
}

public enum PerceptionCaptureFailureKind: String, Codable, Equatable, Sendable {
    case permissionDenied
    case shareableContentFailed
    case windowNotFound
    case windowAmbiguous
    case headlessWindow
    case streamFailed
    case unknown
}

/// Structured capture failure so the engine can report the exact stage without guessing from prose.
public struct PerceptionCaptureFailure: Error, LocalizedError, Equatable, Sendable {
    public var kind: PerceptionCaptureFailureKind
    public var message: String
    public var detail: String?

    public init(kind: PerceptionCaptureFailureKind, message: String, detail: String? = nil) {
        self.kind = kind
        self.message = message
        self.detail = detail
    }

    public var errorDescription: String? { message }

    public var captureStatus: PerceptionCaptureStatus {
        switch kind {
        case .permissionDenied: return .permissionDenied
        case .shareableContentFailed: return .shareableContentFailed
        case .windowNotFound: return .windowNotFound
        case .windowAmbiguous: return .windowAmbiguous
        case .headlessWindow: return .headlessWindow
        case .streamFailed: return .streamFailed
        case .unknown: return .failed
        }
    }
}

public protocol PerceptionCapturing: AnyObject, Sendable {
    /// Starts observing only the authorized target. Returns a structured failure when capture cannot start;
    /// nil means started and later failures arrive through `onError`.
    func start(target: PerceptionTarget, intervalMilliseconds: Int,
               onSample: @escaping @Sendable (PerceptionSample) -> Void,
               onError: @escaping @Sendable (PerceptionCaptureFailure) -> Void) async -> PerceptionCaptureFailure?
    func stop() async
    /// Latest frame and structured AX text. Called only after a debounced change.
    func latestEvidence() async -> PerceptionEvidence?
}

public struct UITarsInferenceResult: Equatable, Sendable {
    public var raw: String
    public var suggestion: PerceptionSuggestion
    public var model: String
    public var latencyMs: Int
    public var promptTokens: Int?
    public var completionTokens: Int?

    public init(raw: String, suggestion: PerceptionSuggestion, model: String, latencyMs: Int,
                promptTokens: Int? = nil, completionTokens: Int? = nil) {
        self.raw = raw
        self.suggestion = suggestion
        self.model = model
        self.latencyMs = latencyMs
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
    }
}

public protocol UITarsInferring: Sendable {
    func probe(configuration: PerceptionConfiguration) async -> PerceptionModelStatus
    /// Probes, and optionally loads the configured local UI-TARS model when no other model is loaded.
    func ensureLoaded(configuration: PerceptionConfiguration) async -> PerceptionModelStatus
    func infer(imageData: Data, imageWidth: Int, imageHeight: Int, objective: String, context: String?,
               configuration: PerceptionConfiguration) async throws -> UITarsInferenceResult
    /// Unloads only a model this process loaded, only when no other model is loaded and no task is active.
    func unloadOwnedIfSafe(configuration: PerceptionConfiguration, activeScopes: Int) async
}

public enum PerceptionError: LocalizedError, Equatable, Sendable {
    case nonLocalEndpoint(String)
    case invalidEndpoint(String)
    case timeout(TimeInterval)
    case modelUnavailable(String)
    case badResponse(String)
    case transport(String)
    case missingLMS(String)
    case resourceLimit(String)

    public var errorDescription: String? {
        switch self {
        case .nonLocalEndpoint(let host): return "Perception UI-TARS endpoint must be loopback (127.0.0.1, localhost or ::1); refused \(host). Cloud endpoints are disabled."
        case .invalidEndpoint(let text): return "Invalid perception endpoint: \(text)"
        case .timeout(let seconds): return "UI-TARS request timed out after \(Int(seconds))s."
        case .modelUnavailable(let detail): return "UI-TARS unavailable: \(detail)"
        case .badResponse(let detail): return "UI-TARS returned an invalid response: \(detail)"
        case .transport(let detail): return "UI-TARS transport error: \(detail)"
        case .missingLMS(let path): return "LM Studio CLI not found at \(path)."
        case .resourceLimit(let detail): return "UI-TARS auto-load skipped: \(detail)"
        }
    }
}
