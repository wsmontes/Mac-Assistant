import Foundation

/// Decides what happens when a turn ends and nobody is there to say "go on". Used only in Unsupervised mode: it carries on while
/// the plan is unfinished, tries again after a failure, and knows when to leave it.
public struct LongRun {
    enum Next: Equatable {
        case finish
        case goOn(message: String)
        case retry(after: TimeInterval, message: String)
    }

    /// Waits between attempts. A connection that is down for an hour or two does not end the work.
    static let pauses: [TimeInterval] = [20, 120, 600, 1800, 3600]
    /// Reminders in a row that led to nothing new, and reminders in all.
    static let idleLimit = 2
    static let reminderLimit = 40

    private var failures = 0
    private var idle = 0
    private var reminders = 0
    private var answeredQuestion = false
    private var stepsSeen = 0
    private var itemsDone = 0

    /// - Parameter nobodyReads: true for background tasks and routines, where a question would wait for ever.
    mutating func next(turn: TrailTurn, failed failure: String?, cutShort: Bool = false, nobodyReads: Bool) -> Next {
        let steps = turn.steps.count
        let done = turn.items.filter { $0.state == .done }.count
        let advanced = steps > stepsSeen || done > itemsDone
        stepsSeen = steps
        itemsDone = done

        if let failure {
            if advanced { failures = 0 }
            guard !Self.isPermanent(failure), failures < Self.pauses.count else { return .finish }
            failures += 1
            return .retry(after: Self.pauses[failures - 1], message: "[system] You were cut off (\(failure.prefix(200))). \(Self.resumeRule) Carry on from where you stopped.")
        }
        failures = 0
        // It ended its turn on purpose, so the app can restart with the new version.
        if turn.steps.suffix(4).contains(where: { $0.title.contains("self_update") }) { return .finish }
        guard reminders < Self.reminderLimit else { return .finish }

        let open = turn.items.filter { $0.state != .done && $0.state != .failed }
        if cutShort || !open.isEmpty {
            idle = advanced ? 0 : idle + 1
            guard idle < Self.idleLimit else { return .finish }
            reminders += 1
            let left = open.isEmpty ? "" : " Still open in your plan: " + open.prefix(8).map(\.title).joined(separator: "; ") + "."
            return .goOn(message: "[system] Your turn ended and the job is not finished.\(left) Carry on now. If an item is done or no longer needed, update the plan. "
                + "If only the user can unblock it (a password, a CAPTCHA, a permission of macOS), do everything else first, then say exactly what you need and end.")
        }
        if nobodyReads, !answeredQuestion, Self.endsWithQuestion(turn.answer) {
            answeredQuestion = true
            reminders += 1
            return .goOn(message: "[system] Nobody is here to answer. If that question holds up what was asked, choose the most sensible and most reversible answer yourself, "
                + "carry on and say what you chose. If what was asked is already done, do not start anything extra: give the result again, without a question.")
        }
        return .finish
    }

    static let resumeRule = "First check what is already done. Never repeat something that was already sent, published, paid or deleted: if you cannot tell whether it happened, look before doing it."

    /// What a task is told when it goes on after the app closed, an error or a stop.
    public static func resuming(_ job: String) -> String { "You stopped before finishing this job: \(job)\n\n\(resumeRule) Then finish the job." }

    /// Trying again does not bring back a missing key, an empty balance or a missing program.
    static func isPermanent(_ failure: String) -> Bool {
        failure.range(of: #"\b(401|402|403)\b|api[ _-]?key|unauthori[sz]ed|authenticat|insufficient|\bbalance\b|billing|\bOMP\b|not found"#,
                      options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func endsWithQuestion(_ answer: String) -> Bool {
        answer.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t*_)\"”")).hasSuffix("?")
    }
}

/// The settings that limit the assistant belong to the user in every mode, so no text it reads can talk it into widening its own powers.
/// It looks at what an action says it does. It is not a sandbox.
enum OwnLimits {
    private static let preferences = try! NSRegularExpression(pattern: #"\bdefaults\s+(-\S+\s+)*(write|delete|import|rename)\s+\S*(mac-assistant|MacAssistant)|agentMode"#)
    private static let files = try! NSRegularExpression(pattern: #"MacAssistant/(Config|Usage)\.json|Preferences/com\.wsmontes\.mac-assistant"#)
    private static let writing = try! NSRegularExpression(pattern: #"(?<!2)>|\btee\b|\bsed\s+-i|\b(mv|cp|rm|install|ditto)\b|write|dump|plutil\s+-(replace|insert|remove)|PlistBuddy|unlink|remove"#)

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func changes(_ call: ToolCallInfo) -> Bool {
        if ["edit", "delete", "move"].contains(call.kind) {
            return ApprovalPolicy.paths(in: call, relativeTo: call.directory ?? URL(fileURLWithPath: "/")).contains { matches(files, $0) }
        }
        return [ApprovalPolicy.command(of: call), call.rawInput?["code"]?.string].compactMap { $0 }.contains { text in
            let isWrite = matches(writing, text)
            return isWrite && (matches(files, text) || matches(preferences, text))
        }
    }
}
