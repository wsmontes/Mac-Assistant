import AssistantCore
import Foundation

/// Runs scheduled routines in a conversation of their own, so they never mix with what the user is talking about. Nobody is
/// watching, so the session may only read and notify, except in Unsupervised mode.
@MainActor
final class RoutineRunner {
    let session: AgentSession
    private let store: RoutineStore
    private let usage: UsageLog
    private let config: ConfigStore
    private var current: Routine?
    private var startedAt = Date()
    /// A run that takes longer than this is stuck, and would hold up every other routine.
    private var longestRun: TimeInterval { session.policy.mode == .unsupervised ? 2 * 3600 : 20 * 60 }

    /// A routine has something to tell the user. The last value is its conversation in the history.
    var onResult: (Routine, String, UUID) -> Void = { _, _, _ in }
    var onGivenUp: (Routine) -> Void = { _ in }

    init(session: AgentSession, store: RoutineStore, usage: UsageLog, config: ConfigStore) {
        self.session = session
        self.store = store
        self.usage = usage
        self.config = config
        session.isUnattended = true
        session.perceptionScopeID = "routine"
        session.onTurnFinished = { [weak self] in self?.finished($0) }
    }

    func tick(now: Date = Date()) {
        if let routine = current {
            guard now.timeIntervalSince(startedAt) > longestRun else { return }
            Log.error(.routines, "“\(routine.title)” took too long and was stopped")
            current = nil
            session.newChat()
            return
        }
        guard config.bool("initiative.routinesEnabled"),
              !QuietHours.contains(now, spec: config.string("initiative.quietHours")),
              let next = store.nextDue(now: now) else { return }
        // Over the limit it stays due, and runs tomorrow.
        guard usage.day(now).runs < config.int("initiative.dailyRunBudget"), !usage.limitReached(config.int("spend.dailyLimit"), now: now) else { return }
        do {
            guard try store.begin(id: next.id, now: now) else {
                Log.error(.routines, "“\(next.title)” failed too often and was given up")
                onGivenUp(next)
                return
            }
        } catch {
            // Without a record of the run it would start again every few seconds.
            Log.error(.routines, "Could not record the run of “\(next.title)”: \(error.localizedDescription)")
            return
        }
        usage.addRun(now: now)
        current = next
        startedAt = now
        session.newChat()
        session.send("[routine] \(next.title): \(next.prompt)")
    }

    var isRunning: Bool { current != nil }

    /// Stopped by the user: this run is over and is not tried again until it is next due.
    func stop() {
        guard let routine = current else { return }
        current = nil
        Log.attempt(.routines, "Record a stopped routine") { try store.finish(id: routine.id) }
        session.newChat()
    }

    private func finished(_ answer: String) {
        guard let routine = current else { return }
        current = nil
        let conversation = session.conversationID
        defer { session.release() }
        guard session.trail.current?.outcome == .finished else {
            Log.error(.routines, "“\(routine.title)” did not finish: \(session.trail.current?.failure ?? "cancelled")")
            return
        }
        Log.attempt(.routines, "Record a finished routine") { try store.finish(id: routine.id) }
        let text = answer.trimmingCharacters(in: CharacterSet(charactersIn: ". \n")).lowercased()
        if !answer.isEmpty, text != "quiet" { onResult(routine, answer, conversation) }
    }
}
