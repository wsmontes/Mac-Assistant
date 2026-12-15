import Foundation

/// A window or browser target the assistant is explicitly operating.
/// Only this target is captured; never the desktop or unrelated windows.
public struct PerceptionTarget: Codable, Equatable, Hashable, Sendable {
    public var app: String
    public var windowTitle: String?
    public var url: String?

    public init(app: String, windowTitle: String? = nil, url: String? = nil) {
        self.app = app
        self.windowTitle = windowTitle
        self.url = url
    }

    public var key: String {
        let normalizedApp = app.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedTitle = (windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(normalizedApp)|\(normalizedTitle)"
    }
}

public enum PerceptionPhase: String, Codable, Equatable, Sendable {
    case idle
    case observing
    case processing
    case ready
    case unavailable
    case stopped
    case failed
}

public enum PerceptionVisualStatus: String, Codable, Equatable, Sendable {
    case none
    case pending
    case ready
    case modelUnavailable
    case failed
}

/// Where window capture currently stands, reported separately from browser DOM success.
public enum PerceptionCaptureStatus: String, Codable, Equatable, Sendable {
    case idle
    case starting
    case active
    case permissionDenied
    case shareableContentFailed
    case windowNotFound
    case windowAmbiguous
    case headlessWindow
    case streamFailed
    case failed
}

public struct PerceptionSuggestion: Codable, Equatable, Sendable {
    public var action: String
    public var rawAction: String
    public var thought: String?
    public var pointNormalized: [Double]?
    public var pointPixel: [Double]?
    public var endPointNormalized: [Double]?
    public var endPointPixel: [Double]?
    public var content: String?
    public var direction: String?
    public var keys: String?
    public var raw: String
    public var parsed: Bool
    public var parseError: String?

    public init(action: String, rawAction: String, thought: String? = nil, pointNormalized: [Double]? = nil,
                pointPixel: [Double]? = nil, endPointNormalized: [Double]? = nil, endPointPixel: [Double]? = nil,
                content: String? = nil, direction: String? = nil, keys: String? = nil, raw: String,
                parsed: Bool, parseError: String? = nil) {
        self.action = action
        self.rawAction = rawAction
        self.thought = thought
        self.pointNormalized = pointNormalized
        self.pointPixel = pointPixel
        self.endPointNormalized = endPointNormalized
        self.endPointPixel = endPointPixel
        self.content = content
        self.direction = direction
        self.keys = keys
        self.raw = raw
        self.parsed = parsed
        self.parseError = parseError
    }
}

public struct PerceptionModelStatus: Codable, Equatable, Sendable {
    public var model: String
    public var endpoint: String
    public var serverReachable: Bool
    public var available: Bool
    public var loaded: Bool
    public var loadedModels: [String]
    public var ownedByUs: Bool
    public var autoLoadEnabled: Bool
    public var state: String
    public var detail: String?
    public var checkedAt: Date

    public init(model: String, endpoint: String, serverReachable: Bool = false, available: Bool = false,
                loaded: Bool = false, loadedModels: [String] = [], ownedByUs: Bool = false,
                autoLoadEnabled: Bool = false, state: String = "unknown", detail: String? = nil,
                checkedAt: Date = Date()) {
        self.model = model
        self.endpoint = endpoint
        self.serverReachable = serverReachable
        self.available = available
        self.loaded = loaded
        self.loadedModels = loadedModels
        self.ownedByUs = ownedByUs
        self.autoLoadEnabled = autoLoadEnabled
        self.state = state
        self.detail = detail
        self.checkedAt = checkedAt
    }
}

public struct PerceptionScope: Codable, Equatable, Sendable {
    public var taskID: String
    public var objective: String
    public var context: String?
    public var target: PerceptionTarget
    public var generation: Int
    public var revision: Int
    public var phase: PerceptionPhase
    public var startedAt: Date
    public var lastActivityAt: Date
    public var lastSampleAt: Date?

    public init(taskID: String, objective: String, context: String? = nil, target: PerceptionTarget,
                generation: Int = 1, revision: Int = 0, phase: PerceptionPhase = .observing,
                startedAt: Date = Date(), lastActivityAt: Date = Date(), lastSampleAt: Date? = nil) {
        self.taskID = taskID
        self.objective = objective
        self.context = context
        self.target = target
        self.generation = generation
        self.revision = revision
        self.phase = phase
        self.startedAt = startedAt
        self.lastActivityAt = lastActivityAt
        self.lastSampleAt = lastSampleAt
    }
}

public struct PerceptionSnapshot: Codable, Equatable, Sendable {
    public var taskID: String
    public var objective: String
    public var context: String?
    public var target: PerceptionTarget
    public var generation: Int
    public var revision: Int
    public var captureAt: Date
    public var updatedAt: Date
    public var phase: PerceptionPhase
    public var changeDigest: String
    public var ocrText: String?
    public var ocrError: String?
    public var axText: String?
    public var pageTitle: String?
    public var url: String?
    public var visualStatus: PerceptionVisualStatus
    public var visualError: String?
    public var model: String?
    public var latencyMs: Int?
    public var visualCompletedAt: Date?
    public var suggestion: PerceptionSuggestion?
    public var axCharacters: Int
    public var ocrCharacters: Int
    public var domStatus: PerceptionDOMStatus
    public var domError: String?
    public var domText: String?
    public var outlineText: String?
    public var domElementCount: Int
    public var domCharacters: Int
    public var outlineCharacters: Int
    public var domCapturedAt: Date?
    public var domSource: String?
    public var captureStatus: PerceptionCaptureStatus
    public var captureError: String?

    public init(taskID: String, objective: String, context: String? = nil, target: PerceptionTarget,
                generation: Int, revision: Int, captureAt: Date, updatedAt: Date, phase: PerceptionPhase,
                changeDigest: String, ocrText: String? = nil, ocrError: String? = nil, axText: String? = nil,
                pageTitle: String? = nil, url: String? = nil, visualStatus: PerceptionVisualStatus = .none,
                visualError: String? = nil, model: String? = nil, latencyMs: Int? = nil,
                suggestion: PerceptionSuggestion? = nil, axCharacters: Int = 0, ocrCharacters: Int = 0,
                domStatus: PerceptionDOMStatus = .none, domError: String? = nil, domText: String? = nil,
                outlineText: String? = nil, domElementCount: Int = 0, domCharacters: Int = 0,
                outlineCharacters: Int = 0, domCapturedAt: Date? = nil, domSource: String? = nil,
                captureStatus: PerceptionCaptureStatus = .idle, captureError: String? = nil) {
        self.taskID = taskID
        self.objective = objective
        self.context = context
        self.target = target
        self.generation = generation
        self.revision = revision
        self.captureAt = captureAt
        self.updatedAt = updatedAt
        self.phase = phase
        self.changeDigest = changeDigest
        self.ocrText = ocrText
        self.ocrError = ocrError
        self.axText = axText
        self.pageTitle = pageTitle
        self.url = url
        self.visualStatus = visualStatus
        self.visualError = visualError
        self.model = model
        self.latencyMs = latencyMs
        self.visualCompletedAt = nil
        self.suggestion = suggestion
        self.axCharacters = axCharacters
        self.ocrCharacters = ocrCharacters
        self.domStatus = domStatus
        self.domError = domError
        self.domText = domText
        self.outlineText = outlineText
        self.domElementCount = domElementCount
        self.domCharacters = domCharacters
        self.outlineCharacters = outlineCharacters
        self.domCapturedAt = domCapturedAt
        self.domSource = domSource
        self.captureStatus = captureStatus
        self.captureError = captureError
    }

    private enum CodingKeys: String, CodingKey {
        case taskID, objective, context, target, generation, revision, captureAt, updatedAt, phase, changeDigest
        case ocrText, ocrError, axText, pageTitle, url, visualStatus, visualError, model, latencyMs
        case visualCompletedAt, suggestion, axCharacters, ocrCharacters
        case domStatus, domError, domText, outlineText, domElementCount, domCharacters, outlineCharacters
        case domCapturedAt, domSource, captureStatus, captureError
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskID = try c.decode(String.self, forKey: .taskID)
        objective = try c.decode(String.self, forKey: .objective)
        context = try c.decodeIfPresent(String.self, forKey: .context)
        target = try c.decode(PerceptionTarget.self, forKey: .target)
        generation = try c.decode(Int.self, forKey: .generation)
        revision = try c.decode(Int.self, forKey: .revision)
        captureAt = try c.decode(Date.self, forKey: .captureAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        phase = try c.decode(PerceptionPhase.self, forKey: .phase)
        changeDigest = try c.decode(String.self, forKey: .changeDigest)
        ocrText = try c.decodeIfPresent(String.self, forKey: .ocrText)
        ocrError = try c.decodeIfPresent(String.self, forKey: .ocrError)
        axText = try c.decodeIfPresent(String.self, forKey: .axText)
        pageTitle = try c.decodeIfPresent(String.self, forKey: .pageTitle)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        visualStatus = try c.decodeIfPresent(PerceptionVisualStatus.self, forKey: .visualStatus) ?? .none
        visualError = try c.decodeIfPresent(String.self, forKey: .visualError)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs)
        visualCompletedAt = try c.decodeIfPresent(Date.self, forKey: .visualCompletedAt)
        suggestion = try c.decodeIfPresent(PerceptionSuggestion.self, forKey: .suggestion)
        axCharacters = try c.decodeIfPresent(Int.self, forKey: .axCharacters) ?? 0
        ocrCharacters = try c.decodeIfPresent(Int.self, forKey: .ocrCharacters) ?? 0
        domStatus = try c.decodeIfPresent(PerceptionDOMStatus.self, forKey: .domStatus) ?? .none
        domError = try c.decodeIfPresent(String.self, forKey: .domError)
        domText = try c.decodeIfPresent(String.self, forKey: .domText)
        outlineText = try c.decodeIfPresent(String.self, forKey: .outlineText)
        domElementCount = try c.decodeIfPresent(Int.self, forKey: .domElementCount) ?? 0
        domCharacters = try c.decodeIfPresent(Int.self, forKey: .domCharacters) ?? 0
        outlineCharacters = try c.decodeIfPresent(Int.self, forKey: .outlineCharacters) ?? 0
        domCapturedAt = try c.decodeIfPresent(Date.self, forKey: .domCapturedAt)
        domSource = try c.decodeIfPresent(String.self, forKey: .domSource)
        captureStatus = try c.decodeIfPresent(PerceptionCaptureStatus.self, forKey: .captureStatus) ?? .idle
        captureError = try c.decodeIfPresent(String.self, forKey: .captureError)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(taskID, forKey: .taskID)
        try c.encode(objective, forKey: .objective)
        try c.encodeIfPresent(context, forKey: .context)
        try c.encode(target, forKey: .target)
        try c.encode(generation, forKey: .generation)
        try c.encode(revision, forKey: .revision)
        try c.encode(captureAt, forKey: .captureAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(phase, forKey: .phase)
        try c.encode(changeDigest, forKey: .changeDigest)
        try c.encodeIfPresent(ocrText, forKey: .ocrText)
        try c.encodeIfPresent(ocrError, forKey: .ocrError)
        try c.encodeIfPresent(axText, forKey: .axText)
        try c.encodeIfPresent(pageTitle, forKey: .pageTitle)
        try c.encodeIfPresent(url, forKey: .url)
        try c.encode(visualStatus, forKey: .visualStatus)
        try c.encodeIfPresent(visualError, forKey: .visualError)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(latencyMs, forKey: .latencyMs)
        try c.encodeIfPresent(visualCompletedAt, forKey: .visualCompletedAt)
        try c.encodeIfPresent(suggestion, forKey: .suggestion)
        try c.encode(axCharacters, forKey: .axCharacters)
        try c.encode(ocrCharacters, forKey: .ocrCharacters)
        try c.encode(domStatus, forKey: .domStatus)
        try c.encodeIfPresent(domError, forKey: .domError)
        try c.encodeIfPresent(domText, forKey: .domText)
        try c.encodeIfPresent(outlineText, forKey: .outlineText)
        try c.encode(domElementCount, forKey: .domElementCount)
        try c.encode(domCharacters, forKey: .domCharacters)
        try c.encode(outlineCharacters, forKey: .outlineCharacters)
        try c.encodeIfPresent(domCapturedAt, forKey: .domCapturedAt)
        try c.encodeIfPresent(domSource, forKey: .domSource)
        try c.encode(captureStatus, forKey: .captureStatus)
        try c.encodeIfPresent(captureError, forKey: .captureError)
    }
}

public struct PerceptionStats: Codable, Equatable, Sendable {
    public var totalObservations: Int = 0
    public var totalOCRRuns: Int = 0
    public var totalInferenceRuns: Int = 0
    public var discardedStale: Int = 0
    public var lastInferenceLatencyMs: Int?
    public var lastOCRReadyMs: Int?
    public var lastVisionReadyMs: Int?

    public init() {}
}

public struct PerceptionState: Codable, Equatable, Sendable {
    public var version: Int
    public var updatedAt: Date
    public var enabled: Bool
    public var permission: String
    public var model: PerceptionModelStatus
    public var active: [PerceptionScope]
    public var snapshots: [String: PerceptionSnapshot]
    /// Newest first, bounded. Used to resolve the most recent cached result for MCP queries.
    public var recency: [String]
    public var lastError: String?
    public var stats: PerceptionStats

    public static func empty(at date: Date = Date()) -> PerceptionState {
        PerceptionState(version: 1, updatedAt: date, enabled: true, permission: "unknown",
                        model: PerceptionModelStatus(model: "ui-tars-1.5-7b", endpoint: "http://127.0.0.1:1234/v1"),
                        active: [], snapshots: [:], recency: [], lastError: nil, stats: PerceptionStats())
    }

    public mutating func prune(maxSnapshots: Int, maxAge: TimeInterval, now: Date) {
        let activeIDs = Set(active.map(\.taskID))
        recency = recency.filter { snapshots[$0] != nil }
        for id in Array(snapshots.keys) where !recency.contains(id) { recency.append(id) }
        recency.sort { lhs, rhs in
            let l = snapshots[lhs]?.captureAt ?? .distantPast
            let r = snapshots[rhs]?.captureAt ?? .distantPast
            return l > r
        }
        // Drop inactive snapshots past TTL, then cap the total while always retaining active tasks.
        let cutoff = now.addingTimeInterval(-maxAge)
        for id in recency where !activeIDs.contains(id) {
            if let capture = snapshots[id]?.captureAt, capture < cutoff { snapshots[id] = nil }
        }
        let limit = max(1, maxSnapshots)
        if snapshots.count > limit {
            let removable = recency.filter { !activeIDs.contains($0) }
            for id in removable {
                guard snapshots.count > limit else { break }
                snapshots[id] = nil
            }
        }
        recency = recency.filter { snapshots[$0] != nil }
        if recency.count < snapshots.count {
            recency.append(contentsOf: snapshots.keys.filter { !recency.contains($0) })
        }
    }
}

/// The settings the perception engine reads from `Config.json`.
/// All resource limits are clamped here, so a bad config file cannot unbounded the observer.
public struct PerceptionConfiguration: Equatable, Sendable {
    public var enabled: Bool
    public var model: String
    public var endpoint: URL
    public var autoLoadModel: Bool
    public var unloadOwnedAfterSeconds: Int
    public var inferenceTimeoutSeconds: Double
    public var debounceMilliseconds: Int
    public var minIntervalMilliseconds: Int
    public var maxObservationAgeSeconds: Double
    public var idleTimeoutSeconds: Double
    public var maxScopes: Int
    public var maxTextCharacters: Int
    public var contextTokens: Int
    public var captureIntervalMilliseconds: Int
    public var minAvailableMemoryGB: Int
    public var defaultBrowserApp: String
    public var browserDOMEnabled: Bool
    public var browserDOMTimeoutSeconds: Double

    public init(config: ConfigStore) {
        self.enabled = config.bool("perception.enabled")
        let configuredModel = config.string("perception.model").trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = configuredModel.isEmpty ? "ui-tars-1.5-7b" : configuredModel
        let rawEndpoint = config.string("perception.endpoint")
        self.endpoint = URL(string: rawEndpoint) ?? URL(string: "http://127.0.0.1:1234/v1")!
        self.autoLoadModel = config.bool("perception.autoLoadModel")
        self.unloadOwnedAfterSeconds = max(0, config.int("perception.unloadOwnedAfterSeconds"))
        self.inferenceTimeoutSeconds = max(1, Double(config.int("perception.inferenceTimeoutSeconds")))
        self.debounceMilliseconds = max(0, min(5000, config.int("perception.debounceMilliseconds")))
        self.minIntervalMilliseconds = max(0, min(10_000, config.int("perception.minIntervalMilliseconds")))
        self.maxObservationAgeSeconds = max(5, Double(config.int("perception.maxAgeSeconds")))
        self.idleTimeoutSeconds = max(15, Double(config.int("perception.idleTimeoutSeconds")))
        self.maxScopes = max(1, min(8, config.int("perception.maxScopes")))
        self.maxTextCharacters = max(500, min(12_000, config.int("perception.maxTextCharacters")))
        self.contextTokens = max(1024, min(8192, config.int("perception.contextTokens")))
        self.captureIntervalMilliseconds = max(200, min(5000, config.int("perception.captureIntervalMilliseconds")))
        self.minAvailableMemoryGB = max(2, min(32, config.int("perception.minAvailableMemoryGB")))
        let browser = config.string("perception.defaultBrowserApp").trimmingCharacters(in: .whitespacesAndNewlines)
        self.defaultBrowserApp = browser.isEmpty ? "Google Chrome" : browser
        self.browserDOMEnabled = config.bool("perception.browserDOMEnabled")
        self.browserDOMTimeoutSeconds = max(1, min(10, Double(config.int("perception.browserDOMTimeoutSeconds"))))
    }

    public static let fallback = PerceptionConfiguration(
        enabled: true, model: "ui-tars-1.5-7b", endpoint: URL(string: "http://127.0.0.1:1234/v1")!,
        autoLoadModel: true, unloadOwnedAfterSeconds: 120, inferenceTimeoutSeconds: 25,
        debounceMilliseconds: 400, minIntervalMilliseconds: 900, maxObservationAgeSeconds: 30,
        idleTimeoutSeconds: 180, maxScopes: 4, maxTextCharacters: 4000, contextTokens: 4096,
        captureIntervalMilliseconds: 500, minAvailableMemoryGB: 5, defaultBrowserApp: "Google Chrome",
        browserDOMEnabled: true, browserDOMTimeoutSeconds: 2)

    public init(enabled: Bool, model: String, endpoint: URL, autoLoadModel: Bool, unloadOwnedAfterSeconds: Int,
                inferenceTimeoutSeconds: Double, debounceMilliseconds: Int, minIntervalMilliseconds: Int,
                maxObservationAgeSeconds: Double, idleTimeoutSeconds: Double, maxScopes: Int,
                maxTextCharacters: Int, contextTokens: Int, captureIntervalMilliseconds: Int,
                minAvailableMemoryGB: Int = 5, defaultBrowserApp: String,
                browserDOMEnabled: Bool = true, browserDOMTimeoutSeconds: Double = 2) {
        self.enabled = enabled
        self.model = model
        self.endpoint = endpoint
        self.autoLoadModel = autoLoadModel
        self.unloadOwnedAfterSeconds = unloadOwnedAfterSeconds
        self.inferenceTimeoutSeconds = inferenceTimeoutSeconds
        self.debounceMilliseconds = debounceMilliseconds
        self.minIntervalMilliseconds = minIntervalMilliseconds
        self.maxObservationAgeSeconds = maxObservationAgeSeconds
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.maxScopes = maxScopes
        self.maxTextCharacters = maxTextCharacters
        self.contextTokens = contextTokens
        self.captureIntervalMilliseconds = captureIntervalMilliseconds
        self.minAvailableMemoryGB = minAvailableMemoryGB
        self.defaultBrowserApp = defaultBrowserApp
        self.browserDOMEnabled = browserDOMEnabled
        self.browserDOMTimeoutSeconds = max(1, min(10, browserDOMTimeoutSeconds))
    }
}

public struct AgentPerceptionConfig: Equatable, Sendable {
    public var enabled: Bool
    public var defaultBrowserApp: String

    public init(enabled: Bool = true, defaultBrowserApp: String = "Google Chrome") {
        self.enabled = enabled
        self.defaultBrowserApp = defaultBrowserApp
    }
}
