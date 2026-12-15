import Foundation

/// Coordinates task-scoped perception. Capture and primary-agent navigation stay asynchronous;
/// UI-TARS runs one inference at a time, keeps only the latest pending frame, and discards stale results.
public actor PerceptionEngine {
    public struct Dependencies: Sendable {
        public var store: PerceptionStateStore
        public var configuration: @Sendable () -> PerceptionConfiguration
        public var capturerFactory: @Sendable (String) -> any PerceptionCapturing
        public var ocr: any PerceptionOCR
        public var vision: any UITarsInferring
        public var dom: any PerceptionDOMProbing
        public var now: @Sendable () -> Date
        public var sleep: @Sendable (TimeInterval) async throws -> Void
        public var onChange: (@Sendable (PerceptionState) -> Void)?

        public init(store: PerceptionStateStore,
                    configuration: @escaping @Sendable () -> PerceptionConfiguration,
                    capturerFactory: @escaping @Sendable (String) -> any PerceptionCapturing,
                    ocr: any PerceptionOCR,
                    vision: any UITarsInferring,
                    dom: any PerceptionDOMProbing = NoopPerceptionDOMProbe(),
                    now: @escaping @Sendable () -> Date = Date.init,
                    sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { delay in
                        if delay > 0 {
                            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        }
                    },
                    onChange: (@Sendable (PerceptionState) -> Void)? = nil) {
            self.store = store
            self.configuration = configuration
            self.capturerFactory = capturerFactory
            self.ocr = ocr
            self.vision = vision
            self.dom = dom
            self.now = now
            self.sleep = sleep
            self.onChange = onChange
        }
    }

    private struct Session {
        var scope: PerceptionScope
        var capturer: any PerceptionCapturing
        var debouncer: PerceptionDebouncer
        var debounceTask: Task<Void, Never>?
        var inactivityTask: Task<Void, Never>?
        var domTask: Task<Void, Never>?
        var domDebounceTask: Task<Void, Never>?
        var latestSample: PerceptionSample?
        var processing = false
        var pendingSample: PerceptionSample?
        var lastProcessedDigest: String?
        var captureStopped = false
        var lastDOMStartedAt: Date?
    }

    private struct PendingInference: Sendable {
        var taskID: String
        var generation: Int
        var revision: Int
        var evidence: PerceptionEvidence
        var objective: String
        var context: String?
    }

    private let deps: Dependencies
    private var sessions: [String: Session] = [:]
    private var snapshots: [String: PerceptionSnapshot]
    private var recency: [String]
    private var stats: PerceptionStats
    private var modelStatus: PerceptionModelStatus
    private var permission: String
    private var lastError: String?
    private var pendingInference: PendingInference?
    private var inferenceInFlight = false
    private var currentInferenceTaskID: String?
    private var inferenceTask: Task<Void, Never>?
    private var unloadTask: Task<Void, Never>?
    private var captureTasks: [String: Task<Void, Never>] = [:]
    private var modelProbeInFlight = false

    public init(dependencies: Dependencies) {
        self.deps = dependencies
        let config = dependencies.configuration()
        let loaded = dependencies.store.load()
        self.snapshots = loaded.snapshots
        self.recency = loaded.recency
        self.stats = loaded.stats
        self.permission = loaded.permission
        self.lastError = loaded.lastError
        if loaded.model.model == config.model && loaded.model.endpoint == config.endpoint.absoluteString {
            self.modelStatus = loaded.model
            self.modelStatus.autoLoadEnabled = config.autoLoadModel
        } else {
            self.modelStatus = PerceptionModelStatus(model: config.model, endpoint: config.endpoint.absoluteString,
                                                     autoLoadEnabled: config.autoLoadModel)
        }
    }

    // MARK: Public lifecycle

    public func setPermission(_ value: String) {
        // An old "no permission" error would keep telling the assistant it cannot see, after the user has allowed it.
        if value == "granted", permission != value { lastError = nil }
        permission = value
        persist()
    }

    /// Starts observing one explicit target for one task. Repeating the same task/target does not start a second run.
    @discardableResult
    public func activate(taskID: String, objective: String, context: String? = nil, target: PerceptionTarget) async -> Bool {
        let config = deps.configuration()
        guard config.enabled, !taskID.isEmpty, !target.app.isEmpty else { return false }
        let now = deps.now()
        let boundedObjective = String(objective.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
        let boundedContext = context.map { String($0.prefix(1000)) }

        if let existing = sessions[taskID] {
            if existing.scope.target.key == target.key {
                sessions[taskID]?.scope.objective = boundedObjective
                sessions[taskID]?.scope.context = boundedContext
                sessions[taskID]?.scope.lastActivityAt = now
                resetInactivity(taskID)
                // Repeated activation is a fresh browser signal: invalidate and refresh DOM without touching capture.
                scheduleDOMInvalidation(taskID: taskID, generation: existing.scope.generation)
                persist()
                return true
            }
            let oldGeneration = existing.scope.generation
            await stopSessionInternal(taskID, reason: "target_changed")
            return await startSession(taskID: taskID, objective: boundedObjective, context: boundedContext,
                                      target: target, generation: oldGeneration + 1, config: config, now: now)
        }

        // One capture per target window: if another task was observing the same window, it yields to this task.
        if let other = sessions.values.first(where: { $0.scope.target.key == target.key && $0.scope.taskID != taskID }) {
            await stopSessionInternal(other.scope.taskID, reason: "window_switched")
        }

        // Bounded concurrent scopes. Evict the least recently active task.
        while sessions.count >= config.maxScopes {
            guard let oldest = sessions.values.min(by: { $0.scope.lastActivityAt < $1.scope.lastActivityAt }) else { break }
            await stopSessionInternal(oldest.scope.taskID, reason: "max_scopes")
        }

        return await startSession(taskID: taskID, objective: boundedObjective, context: boundedContext,
                                  target: target, generation: 1, config: config, now: now)
    }

    /// Called when a browser tool or navigation completes; refreshes objective/context and keeps the scope alive.
    /// `refreshDOM` is set for browser navigation/tool events: it invalidates old DOM and schedules a debounced probe.
    public func touch(taskID: String, objective: String? = nil, context: String? = nil, target: PerceptionTarget? = nil,
                      refreshDOM: Bool = false) async {
        guard let session = sessions[taskID] else { return }
        if let target, target.key != session.scope.target.key {
            await activate(taskID: taskID, objective: objective ?? session.scope.objective,
                           context: context ?? session.scope.context, target: target)
            return
        }
        if let objective, !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sessions[taskID]?.scope.objective = String(objective.prefix(2000))
        }
        if let context {
            sessions[taskID]?.scope.context = String(context.prefix(1000))
        }
        sessions[taskID]?.scope.lastActivityAt = deps.now()
        resetInactivity(taskID)
        if refreshDOM {
            scheduleDOMInvalidation(taskID: taskID, generation: session.scope.generation)
        }
        persist()
    }

    public func stop(taskID: String, reason: String = "stopped") async {
        await stopSessionInternal(taskID, reason: reason)
        persist()
        scheduleIdleUnload()
    }

    public func stopAll(reason: String = "stopped") async {
        for id in Array(sessions.keys) {
            await stopSessionInternal(id, reason: reason)
        }
        persist()
        scheduleIdleUnload()
    }

    public func refreshModelStatus() async -> PerceptionModelStatus {
        let config = deps.configuration()
        let status = await deps.vision.probe(configuration: config)
        modelStatus = status
        persist()
        return modelStatus
    }

    /// Read-only local model probe, independent of capture/screenshot availability.
    private func probeModelIfNeeded(force: Bool = false) {
        let config = deps.configuration()
        guard config.enabled, !modelProbeInFlight else { return }
        let age = deps.now().timeIntervalSince(modelStatus.checkedAt)
        if !force, modelStatus.state != "unknown", modelStatus.serverReachable, age < 30 { return }
        modelProbeInFlight = true
        let vision = deps.vision
        Task { [weak self] in
            let status = await vision.probe(configuration: config)
            guard let self else { return }
            await self.finishModelProbe(status)
        }
    }

    private func finishModelProbe(_ status: PerceptionModelStatus) {
        modelProbeInFlight = false
        modelStatus = status
        persist()
    }

    /// Applies a config toggle immediately: turning perception off cancels all active observations.
    public func configurationChanged() async {
        let config = deps.configuration()
        if !config.enabled {
            await stopAll(reason: "disabled")
        } else {
            modelStatus.autoLoadEnabled = config.autoLoadModel
            persist()
        }
    }

    public func currentState() -> PerceptionState {
        let config = deps.configuration()
        return buildState(now: deps.now(), config: config)
    }

    // MARK: Session management

    private func startSession(taskID: String, objective: String, context: String?, target: PerceptionTarget,
                              generation: Int, config: PerceptionConfiguration, now: Date) async -> Bool {
        let capturer = deps.capturerFactory(taskID)
        let debouncer = PerceptionDebouncer(debounce: Double(config.debounceMilliseconds) / 1000,
                                            minInterval: Double(config.minIntervalMilliseconds) / 1000)
        let scope = PerceptionScope(taskID: taskID, objective: objective, context: context, target: target,
                                    generation: generation, revision: 0, phase: .observing,
                                    startedAt: now, lastActivityAt: now)
        let domEligible = config.browserDOMEnabled && PerceptionBrowserTarget.isBrowserApp(target.app)
        // A target change invalidates the old cached result: never return the previous page for the new target.
        snapshots[taskID] = nil
        recency.removeAll { $0 == taskID }
        sessions[taskID] = Session(scope: scope, capturer: capturer, debouncer: debouncer)
        storeSnapshot(PerceptionSnapshot(
            taskID: taskID, objective: objective, context: context, target: target,
            generation: generation, revision: 0, captureAt: now, updatedAt: now,
            phase: .observing, changeDigest: "activation", visualStatus: .none,
            domStatus: domEligible ? .pending : .none, captureStatus: .starting))
        resetInactivity(taskID)
        probeModelIfNeeded()
        persist()

        if domEligible {
            // DOM/outline observation starts directly from activation, independent of ScreenCaptureKit or frames.
            startDOMProbeNow(taskID: taskID, generation: generation, target: target, revision: 0)
        }

        let captureTask = Task { [weak self] in
            guard let self else { return }
            let failure = await capturer.start(
                target: target,
                intervalMilliseconds: config.captureIntervalMilliseconds,
                onSample: { sample in
                    Task { await self.receiveSample(taskID: taskID, generation: generation, sample: sample) }
                },
                onError: { failure in
                    Task { await self.receiveCaptureError(taskID: taskID, generation: generation, failure: failure) }
                })
            if let failure {
                await self.receiveCaptureError(taskID: taskID, generation: generation, failure: failure)
            } else {
                await self.markCaptureActive(taskID: taskID, generation: generation)
            }
        }
        captureTasks[taskID] = captureTask
        return true
    }

    private func markCaptureActive(taskID: String, generation: Int) async {
        guard let session = sessions[taskID], session.scope.generation == generation else { return }
        guard var snapshot = snapshots[taskID], snapshot.generation == generation else { return }
        snapshot.captureStatus = .active
        snapshot.captureError = nil
        snapshot.updatedAt = deps.now()
        snapshots[taskID] = snapshot
        recency.removeAll { $0 == taskID }
        recency.insert(taskID, at: 0)
        persist()
    }

    private func stopSessionInternal(_ taskID: String, reason: String) async {
        guard let session = sessions.removeValue(forKey: taskID) else { return }
        session.debounceTask?.cancel()
        session.inactivityTask?.cancel()
        session.domTask?.cancel()
        session.domDebounceTask?.cancel()
        captureTasks[taskID]?.cancel()
        captureTasks[taskID] = nil
        if !session.captureStopped {
            await session.capturer.stop()
        }
        if var snapshot = snapshots[taskID] {
            snapshot.phase = .stopped
            snapshot.updatedAt = deps.now()
            snapshots[taskID] = snapshot
        }
        // Any pending inference for this task is intentionally dropped; it will be recognized as stale.
        if let pending = pendingInference, pending.taskID == taskID { pendingInference = nil }
        if currentInferenceTaskID == taskID {
            inferenceTask?.cancel()
        }
        _ = reason
    }

    private func resetInactivity(_ taskID: String) {
        sessions[taskID]?.inactivityTask?.cancel()
        guard let generation = sessions[taskID]?.scope.generation else { return }
        let delay = deps.configuration().idleTimeoutSeconds
        sessions[taskID]?.inactivityTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.deps.sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self.inactivityFired(taskID: taskID, generation: generation)
        }
    }

    private func inactivityFired(taskID: String, generation: Int) async {
        guard let session = sessions[taskID], session.scope.generation == generation else { return }
        await stopSessionInternal(taskID, reason: "idle_timeout")
        persist()
        scheduleIdleUnload()
    }

    // MARK: Capture and debounce

    private func receiveSample(taskID: String, generation: Int, sample: PerceptionSample) async {
        guard var session = sessions[taskID], session.scope.generation == generation, !session.captureStopped else {
            stats.discardedStale += 1
            return
        }
        let decision = session.debouncer.note(digest: sample.fingerprint, at: sample.capturedAt)
        session.latestSample = sample
        session.scope.lastSampleAt = sample.capturedAt
        sessions[taskID] = session

        switch decision.action {
        case .ignoreUnchanged:
            return
        case .emit:
            await processLatest(taskID: taskID, generation: generation, sample: sample)
        case .schedule:
            if let deadline = decision.deadline { scheduleDebounce(taskID: taskID, generation: generation, deadline: deadline) }
        }
    }

    private func scheduleDebounce(taskID: String, generation: Int, deadline: Date) {
        sessions[taskID]?.debounceTask?.cancel()
        let delay = max(0, deadline.timeIntervalSince(deps.now()))
        sessions[taskID]?.debounceTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.deps.sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self.debounceFired(taskID: taskID, generation: generation)
        }
    }

    private func debounceFired(taskID: String, generation: Int) async {
        guard var session = sessions[taskID], session.scope.generation == generation else { return }
        let decision = session.debouncer.flush(at: deps.now())
        sessions[taskID] = session
        switch decision.action {
        case .ignoreUnchanged:
            return
        case .schedule:
            if let deadline = decision.deadline { scheduleDebounce(taskID: taskID, generation: generation, deadline: deadline) }
        case .emit:
            guard let sample = session.latestSample else { return }
            await processLatest(taskID: taskID, generation: generation, sample: sample)
        }
    }

    private func processLatest(taskID: String, generation: Int, sample: PerceptionSample) async {
        guard var session = sessions[taskID], session.scope.generation == generation else {
            stats.discardedStale += 1
            return
        }
        if session.processing {
            // Latest-only queue: a newer change replaces any waiting frame; nothing accumulates.
            session.pendingSample = sample
            sessions[taskID] = session
            return
        }
        session.processing = true
        session.lastProcessedDigest = sample.fingerprint
        let revision = session.scope.revision + 1
        session.scope.revision = revision
        session.scope.phase = .processing
        let target = session.scope.target
        let objective = session.scope.objective
        let context = session.scope.context
        let capturer = session.capturer
        sessions[taskID] = session

        let config = deps.configuration()
        let domEligible = config.browserDOMEnabled && PerceptionBrowserTarget.isBrowserApp(target.app)
        let now = deps.now()
        let pending = PerceptionSnapshot(taskID: taskID, objective: objective, context: context, target: target,
                                         generation: generation, revision: revision, captureAt: sample.capturedAt,
                                         updatedAt: now, phase: .processing, changeDigest: sample.fingerprint,
                                         pageTitle: sample.pageTitle, url: sample.url, visualStatus: .pending,
                                         domStatus: domEligible ? .pending : .none)
        storeSnapshot(pending)
        session.domDebounceTask?.cancel()
        sessions[taskID]?.domDebounceTask = nil
        sessions[taskID]?.domTask?.cancel()
        sessions[taskID]?.domTask = nil
        if domEligible {
            startDOMProbeNow(taskID: taskID, generation: generation, target: target, revision: revision)
        }
        stats.totalObservations += 1
        lastError = nil
        persist()

        let evidence = await capturer.latestEvidence()
        guard let sessionAfterEvidence = sessions[taskID],
              sessionAfterEvidence.scope.generation == generation,
              sessionAfterEvidence.scope.revision == revision else {
            stats.discardedStale += 1
            await finishProcessing(taskID: taskID, generation: generation, processedDigest: sample.fingerprint)
            return
        }
        guard let evidence else {
            updateSnapshot(taskID: taskID, generation: generation, revision: revision) { snapshot in
                snapshot.phase = .failed
                snapshot.updatedAt = self.deps.now()
                snapshot.visualStatus = .modelUnavailable
                snapshot.visualError = "No frame available for the target window."
            }
            persist()
            await finishProcessing(taskID: taskID, generation: generation, processedDigest: sample.fingerprint)
            return
        }

        var ocrResult: PerceptionOCRResult?
        var ocrFailure: String?
        if let imageData = evidence.imageData, !imageData.isEmpty {
            do {
                let result = try await deps.ocr.recognize(imageData: imageData)
                ocrResult = result
            } catch {
                ocrFailure = error.localizedDescription
            }
        }
        guard let sessionAfterOCR = sessions[taskID],
              sessionAfterOCR.scope.generation == generation,
              sessionAfterOCR.scope.revision == revision else {
            stats.discardedStale += 1
            await finishProcessing(taskID: taskID, generation: generation, processedDigest: sample.fingerprint)
            return
        }

        let limit = config.maxTextCharacters
        let ocrText = ocrResult?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedOCR = (ocrText?.isEmpty ?? true) ? nil : String(ocrText!.prefix(limit))
        let axRaw = evidence.axText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedAX = (axRaw?.isEmpty ?? true) ? nil : String(axRaw!.prefix(limit))
        let captureAt = evidence.capturedAt
        let readyAt = deps.now()
        let ocrLatency = max(0, Int(readyAt.timeIntervalSince(sample.capturedAt) * 1000))

        updateSnapshot(taskID: taskID, generation: generation, revision: revision) { snapshot in
            snapshot.captureAt = captureAt
            snapshot.updatedAt = readyAt
            snapshot.phase = .ready
            snapshot.ocrText = boundedOCR
            snapshot.ocrError = ocrFailure
            snapshot.axText = boundedAX
            snapshot.axCharacters = axRaw?.count ?? 0
            snapshot.ocrCharacters = ocrText?.count ?? 0
            if snapshot.domStatus != .ready || snapshot.pageTitle?.isEmpty != false {
                snapshot.pageTitle = evidence.pageTitle ?? sample.pageTitle
            }
            if snapshot.domStatus != .ready || snapshot.url?.isEmpty != false {
                snapshot.url = evidence.url ?? sample.url
            }
            snapshot.visualStatus = .pending
            snapshot.visualError = nil
        }
        stats.totalOCRRuns += 1
        stats.lastOCRReadyMs = ocrLatency
        sessions[taskID]?.scope.phase = .ready
        persist()

        let canInfer = evidence.imageData?.isEmpty == false && !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if canInfer {
            enqueueInference(PendingInference(taskID: taskID, generation: generation, revision: revision,
                                             evidence: evidence, objective: objective, context: context))
        } else {
            updateSnapshot(taskID: taskID, generation: generation, revision: revision) { snapshot in
                snapshot.visualStatus = .modelUnavailable
                snapshot.visualError = evidence.imageData == nil ? "No screenshot available." : "No objective set for this task."
            }
            persist()
        }
        await finishProcessing(taskID: taskID, generation: generation, processedDigest: sample.fingerprint)
    }

    /// Invalidates cached DOM and schedules a debounced probe, driven by browser navigation/tool events.
    private func scheduleDOMInvalidation(taskID: String, generation: Int) {
        let config = deps.configuration()
        guard var session = sessions[taskID], session.scope.generation == generation else { return }
        let target = session.scope.target
        guard config.browserDOMEnabled, PerceptionBrowserTarget.isBrowserApp(target.app) else { return }
        session.domDebounceTask?.cancel()
        session.domTask?.cancel()
        session.domTask = nil
        session.scope.revision += 1
        session.scope.phase = .observing
        let revision = session.scope.revision
        let now = deps.now()
        var snapshot = snapshots[taskID] ?? PerceptionSnapshot(
            taskID: taskID, objective: session.scope.objective, context: session.scope.context, target: target,
            generation: generation, revision: revision, captureAt: now, updatedAt: now, phase: .observing,
            changeDigest: "navigation", visualStatus: .none, domStatus: .pending, captureStatus: .idle)
        snapshot.objective = session.scope.objective
        snapshot.context = session.scope.context
        snapshot.generation = generation
        snapshot.revision = revision
        snapshot.phase = .observing
        snapshot.domStatus = .pending
        snapshot.domError = nil
        snapshot.domText = nil
        snapshot.outlineText = nil
        snapshot.domElementCount = 0
        snapshot.domCharacters = 0
        snapshot.outlineCharacters = 0
        snapshot.domCapturedAt = nil
        snapshot.domSource = nil
        snapshot.updatedAt = now
        snapshots[taskID] = snapshot
        recency.removeAll { $0 == taskID }
        recency.insert(taskID, at: 0)
        let debounce = Double(config.debounceMilliseconds) / 1000
        var delay = max(0, debounce)
        if let last = session.lastDOMStartedAt {
            let spaced = Double(config.minIntervalMilliseconds) / 1000 - now.timeIntervalSince(last)
            delay = max(delay, spaced)
        }
        if delay <= 0 {
            sessions[taskID] = session
            startDOMProbeNow(taskID: taskID, generation: generation, target: target, revision: revision)
            return
        }
        session.domDebounceTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.deps.sleep(delay)
            } catch { return }
            guard !Task.isCancelled else { return }
            await self.domDebounceFired(taskID: taskID, generation: generation, revision: revision, target: target)
        }
        sessions[taskID] = session
    }

    private func domDebounceFired(taskID: String, generation: Int, revision: Int, target: PerceptionTarget) async {
        guard let session = sessions[taskID],
              session.scope.generation == generation,
              session.scope.revision == revision,
              session.scope.target.key == target.key else {
            stats.discardedStale += 1
            persist()
            return
        }
        startDOMProbeNow(taskID: taskID, generation: generation, target: target, revision: revision)
    }

    private func startDOMProbeNow(taskID: String, generation: Int, target: PerceptionTarget, revision: Int) {
        guard let session = sessions[taskID],
              session.scope.generation == generation,
              session.scope.revision == revision,
              session.scope.target.key == target.key else {
            stats.discardedStale += 1
            persist()
            return
        }
        sessions[taskID]?.domTask?.cancel()
        sessions[taskID]?.lastDOMStartedAt = deps.now()
        let domTask = Task { [weak self] in
            guard let self else { return }
            await self.runDOMProbe(taskID: taskID, generation: generation, revision: revision, target: target)
        }
        sessions[taskID]?.domTask = domTask
    }

    private func runDOMProbe(taskID: String, generation: Int, revision: Int, target: PerceptionTarget) async {
        let config = deps.configuration()
        let request = PerceptionDOMRequest(taskID: taskID, target: target, generation: generation, revision: revision,
                                           maxCharacters: config.maxTextCharacters,
                                           timeoutSeconds: config.browserDOMTimeoutSeconds)
        do {
            let evidence = try await deps.dom.read(request)
            if Task.isCancelled {
                stats.discardedStale += 1
                persist()
                return
            }
            guard let session = sessions[taskID],
                  session.scope.generation == generation,
                  session.scope.revision == revision,
                  session.scope.target.key == target.key else {
                stats.discardedStale += 1
                persist()
                return
            }
            let limit = config.maxTextCharacters
            let text = evidence.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let outline = evidence.outline.trimmingCharacters(in: .whitespacesAndNewlines)
            let now = deps.now()
            updateSnapshot(taskID: taskID, generation: generation, revision: revision) { snapshot in
                snapshot.domStatus = .ready
                snapshot.domError = nil
                snapshot.domText = text.isEmpty ? nil : String(text.prefix(limit))
                snapshot.outlineText = outline.isEmpty ? nil : String(outline.prefix(limit))
                snapshot.domCharacters = text.count
                snapshot.outlineCharacters = outline.count
                snapshot.domElementCount = evidence.elementCount
                snapshot.domCapturedAt = evidence.capturedAt
                snapshot.domSource = evidence.source
                if let title = evidence.pageTitle, !title.isEmpty { snapshot.pageTitle = title }
                if let url = evidence.url, !url.isEmpty { snapshot.url = url }
                if snapshot.phase != .processing && snapshot.visualStatus != .pending {
                    snapshot.phase = .ready
                }
                snapshot.updatedAt = now
            }
            if let phase = snapshots[taskID]?.phase, phase == .ready {
                sessions[taskID]?.scope.phase = .ready
            }
            persist()
        } catch is CancellationError {
            stats.discardedStale += 1
            persist()
        } catch {
            if Task.isCancelled {
                stats.discardedStale += 1
                persist()
                return
            }
            guard let session = sessions[taskID],
                  session.scope.generation == generation,
                  session.scope.revision == revision,
                  session.scope.target.key == target.key else {
                stats.discardedStale += 1
                persist()
                return
            }
            let now = deps.now()
            updateSnapshot(taskID: taskID, generation: generation, revision: revision) { snapshot in
                snapshot.domStatus = Self.domFailureStatus(error)
                snapshot.domError = error.localizedDescription
                snapshot.domSource = "omp_browser_relay"
                snapshot.updatedAt = now
            }
            persist()
        }
    }

    private static func domFailureStatus(_ error: Error) -> PerceptionDOMStatus {
        guard let domError = error as? PerceptionDOMError else { return .failed }
        switch domError {
        case .invalidRelay, .protocolError:
            return .failed
        case .unavailable, .unsupportedApp, .targetNotFound, .ambiguousTab, .timeout:
            return .unavailable
        }
    }

    private func finishProcessing(taskID: String, generation: Int, processedDigest: String) async {
        guard var session = sessions[taskID], session.scope.generation == generation else { return }
        session.processing = false
        let next = session.pendingSample
        session.pendingSample = nil
        sessions[taskID] = session
        guard let next, next.fingerprint != processedDigest else { return }
        // The capture is a latest-only queue; process at most one queued frame after OCR finishes.
        if let current = sessions[taskID], !current.processing {
            await processLatest(taskID: taskID, generation: generation, sample: next)
        }
    }

    // MARK: UI-TARS single-flight queue

    private func enqueueInference(_ item: PendingInference) {
        // Latest-only: an older pending frame never runs.
        pendingInference = item
        startInferenceLoopIfNeeded()
    }

    private func startInferenceLoopIfNeeded() {
        guard !inferenceInFlight, pendingInference != nil else { return }
        inferenceInFlight = true
        inferenceTask = Task { [weak self] in
            await self?.runInferenceLoop()
        }
    }

    private func runInferenceLoop() async {
        while !Task.isCancelled, let item = pendingInference {
            pendingInference = nil
            currentInferenceTaskID = item.taskID
            await runInference(item)
            currentInferenceTaskID = nil
        }
        currentInferenceTaskID = nil
        inferenceInFlight = false
        inferenceTask = nil
        if pendingInference != nil {
            startInferenceLoopIfNeeded()
        }
    }

    private func runInference(_ item: PendingInference) async {
        let config = deps.configuration()
        guard let session = sessions[item.taskID],
              session.scope.generation == item.generation,
              session.scope.revision == item.revision else {
            stats.discardedStale += 1
            persist()
            return
        }
        let status = await deps.vision.ensureLoaded(configuration: config)
        if Task.isCancelled {
            stats.discardedStale += 1
            persist()
            return
        }
        guard let current = sessions[item.taskID],
              current.scope.generation == item.generation,
              current.scope.revision == item.revision else {
            stats.discardedStale += 1
            modelStatus = status
            persist()
            return
        }
        modelStatus = status
        guard status.loaded else {
            let detail = status.detail ?? "UI-TARS is not loaded."
            updateSnapshot(taskID: item.taskID, generation: item.generation, revision: item.revision) { snapshot in
                snapshot.updatedAt = self.deps.now()
                snapshot.visualStatus = .modelUnavailable
                snapshot.visualError = detail
                snapshot.model = config.model
            }
            persist()
            return
        }
        guard let imageData = item.evidence.imageData, !imageData.isEmpty else {
            updateSnapshot(taskID: item.taskID, generation: item.generation, revision: item.revision) { snapshot in
                snapshot.updatedAt = self.deps.now()
                snapshot.visualStatus = .modelUnavailable
                snapshot.visualError = "No image for UI-TARS."
            }
            persist()
            return
        }
        do {
            let result = try await deps.vision.infer(imageData: imageData,
                                                     imageWidth: item.evidence.width,
                                                     imageHeight: item.evidence.height,
                                                     objective: item.objective, context: item.context,
                                                     configuration: config)
            if Task.isCancelled {
                stats.discardedStale += 1
                persist()
                return
            }
            guard let latest = sessions[item.taskID],
                  latest.scope.generation == item.generation,
                  latest.scope.revision == item.revision else {
                stats.discardedStale += 1
                persist()
                return
            }
            let now = deps.now()
            updateSnapshot(taskID: item.taskID, generation: item.generation, revision: item.revision) { snapshot in
                snapshot.updatedAt = now
                snapshot.phase = .ready
                snapshot.visualStatus = .ready
                snapshot.visualError = nil
                snapshot.model = result.model
                snapshot.latencyMs = result.latencyMs
                snapshot.suggestion = result.suggestion
                snapshot.visualCompletedAt = now
            }
            stats.totalInferenceRuns += 1
            stats.lastInferenceLatencyMs = result.latencyMs
            if let captureAt = snapshots[item.taskID]?.captureAt {
                stats.lastVisionReadyMs = max(0, Int(now.timeIntervalSince(captureAt) * 1000))
            }
            persist()
        } catch {
            if Task.isCancelled || error is CancellationError {
                stats.discardedStale += 1
                persist()
                return
            }
            guard let latest = sessions[item.taskID],
                  latest.scope.generation == item.generation,
                  latest.scope.revision == item.revision else {
                stats.discardedStale += 1
                persist()
                return
            }
            updateSnapshot(taskID: item.taskID, generation: item.generation, revision: item.revision) { snapshot in
                snapshot.updatedAt = self.deps.now()
                snapshot.visualStatus = .modelUnavailable
                snapshot.visualError = error.localizedDescription
                snapshot.model = config.model
            }
            modelStatus.detail = error.localizedDescription
            persist()
        }
    }

    private func scheduleIdleUnload() {
        unloadTask?.cancel()
        let config = deps.configuration()
        guard config.unloadOwnedAfterSeconds > 0 else { return }
        let delay = Double(config.unloadOwnedAfterSeconds)
        unloadTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.deps.sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self.unloadIfIdle()
        }
    }

    private func unloadIfIdle() async {
        guard sessions.isEmpty else { return }
        let config = deps.configuration()
        await deps.vision.unloadOwnedIfSafe(configuration: config, activeScopes: 0)
        if let reloaded = Optional(await deps.vision.probe(configuration: config)) {
            modelStatus = reloaded
            persist()
        }
    }

    // MARK: Capture failures

    private func receiveCaptureError(taskID: String, generation: Int, failure: PerceptionCaptureFailure) async {
        guard let session = sessions[taskID], session.scope.generation == generation else { return }
        let config = deps.configuration()
        let domEligible = config.browserDOMEnabled && PerceptionBrowserTarget.isBrowserApp(session.scope.target.app)
        lastError = failure.message
        if failure.kind == .permissionDenied {
            permission = "needsPermission"
        }
        let now = deps.now()
        var snapshot = snapshots[taskID] ?? PerceptionSnapshot(
            taskID: taskID, objective: session.scope.objective, context: session.scope.context,
            target: session.scope.target, generation: generation, revision: session.scope.revision,
            captureAt: now, updatedAt: now, phase: .observing, changeDigest: "capture_failed",
            visualStatus: .none, domStatus: domEligible ? .pending : .none)
        snapshot.captureStatus = failure.captureStatus
        snapshot.captureError = failure.message
        snapshot.updatedAt = now
        if snapshot.visualStatus == .pending || snapshot.visualStatus == .none {
            snapshot.visualStatus = .modelUnavailable
            snapshot.visualError = failure.message
        }
        if !domEligible {
            snapshot.phase = .unavailable
        }
        snapshots[taskID] = snapshot
        recency.removeAll { $0 == taskID }
        recency.insert(taskID, at: 0)

        // Stop only the failed capture; a browser scope stays alive in DOM-only mode and keeps refreshing on signals.
        sessions[taskID]?.captureStopped = true
        captureTasks[taskID] = nil
        await session.capturer.stop()

        if !domEligible {
            await stopSessionInternal(taskID, reason: "capture_error")
            if var stopped = snapshots[taskID] {
                stopped.phase = .unavailable
                stopped.updatedAt = deps.now()
                snapshots[taskID] = stopped
            }
            persist()
            scheduleIdleUnload()
        } else {
            let domReady = snapshots[taskID]?.domStatus == .ready
            if domReady {
                sessions[taskID]?.scope.phase = .ready
            } else {
                sessions[taskID]?.scope.phase = .observing
                if snapshots[taskID]?.phase != .ready { snapshots[taskID]?.phase = .observing }
            }
            persist()
        }
    }

    // MARK: State helpers

    private func storeSnapshot(_ snapshot: PerceptionSnapshot) {
        snapshots[snapshot.taskID] = snapshot
        recency.removeAll { $0 == snapshot.taskID }
        recency.insert(snapshot.taskID, at: 0)
    }

    private func updateSnapshot(taskID: String, generation: Int, revision: Int,
                                _ body: (inout PerceptionSnapshot) -> Void) {
        guard var snapshot = snapshots[taskID],
              snapshot.generation == generation,
              snapshot.revision == revision else { return }
        body(&snapshot)
        snapshots[taskID] = snapshot
        recency.removeAll { $0 == taskID }
        recency.insert(taskID, at: 0)
    }

    private func buildState(now: Date, config: PerceptionConfiguration) -> PerceptionState {
        var state = PerceptionState(version: 1, updatedAt: now, enabled: config.enabled, permission: permission,
                                    model: modelStatus,
                                    active: sessions.values.map(\.scope).sorted { $0.startedAt < $1.startedAt },
                                    snapshots: snapshots, recency: recency, lastError: lastError, stats: stats)
        state.prune(maxSnapshots: max(4, config.maxScopes * 2), maxAge: config.maxObservationAgeSeconds, now: now)
        snapshots = state.snapshots
        recency = state.recency
        return state
    }

    private func persist() {
        let config = deps.configuration()
        let now = deps.now()
        let state = buildState(now: now, config: config)
        deps.store.save(state)
        deps.onChange?(state)
    }
}
