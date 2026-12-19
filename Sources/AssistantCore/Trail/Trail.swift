import Foundation

// The Trail is the structure behind a conversation with the assistant: for each thing the user asked,
// a tree of what the agent planned, did and thought. It is built from the agent's own events (see
// `TrailBuilder`) and holds no interface code.

public enum TrailState: String, Codable, Sendable {
    case pending, running, done, failed
    /// A plan item the agent dropped or reworded before finishing it.
    case replaced
}

public struct TrailNode: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// A group of plan items, as declared by the agent's `todo` tool.
        case phase
        /// One planned item.
        case item
        /// One tool call.
        case step
        /// A pending thought of the agent, in its own words.
        case thought
        /// Something the agent said in the middle of its work. The last one of a turn is the answer.
        case say
        /// One subagent started by a `task` call.
        case subagent
    }

    public var id: String
    public var parent: String?
    public var kind: Kind
    public var title: String
    public var state: TrailState
    /// Failure message, the full text of a thought or a spoken message, or the reason a plan item was replaced.
    public var detail: String?
    /// The agent's own category for a tool call: read, search, execute, edit, think, other.
    public var toolKind: String?
    public var started: Date?
    public var ended: Date?
    /// What the step produced, when its output says so ("6 files").
    public var produced: String?
    public var subagent: SubagentInfo?

    public var duration: TimeInterval? {
        guard let started, let ended else { return nil }
        return ended.timeIntervalSince(started)
    }
}

public struct SubagentInfo: Codable, Equatable, Sendable {
    public var agent: String
    public var assignment: String
    public var toolCount: Int
    public var tokens: Int
    public var cost: Double
    public var model: String?
    public var lastTool: String?
}

public struct TrailTurn: Identifiable, Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable { case running, finished, cancelled, failed }

    public var id: UUID
    /// What the user asked, in their words.
    public var goal: String
    public var startedAt: Date
    public var endedAt: Date?
    public var outcome: Outcome
    public var failure: String?
    public var nodes: [TrailNode]
    /// Spend for this turn, from the agent's running total.
    public var cost: Double?
    public var contextUsed: Int?
    public var contextSize: Int?
    /// Ids of what was made or changed in this turn, shown as cards under the answer.
    public var materials: [String]?

    public func children(of parent: String?) -> [TrailNode] {
        nodes.filter { $0.parent == parent }
    }

    public func node(_ id: String) -> TrailNode? { nodes.first { $0.id == id } }

    /// The closing message: the last thing said, if nothing else happened after it.
    public var answerNode: TrailNode? {
        guard let last = nodes.last(where: { $0.kind != .thought }), last.kind == .say else { return nil }
        return last
    }

    public var answer: String { answerNode?.detail ?? "" }

    /// Nodes to show as the work, without the closing message.
    public var traceNodes: [TrailNode] {
        guard let answerNode else { return nodes }
        return nodes.filter { $0.id != answerNode.id }
    }

    /// Children of a node, leaving out the closing message, which is shown on its own.
    public func traceChildren(of parent: String?) -> [TrailNode] {
        children(of: parent).filter { $0.id != answerNode?.id }
    }

    public var steps: [TrailNode] { nodes.filter { $0.kind == .step } }
    public var items: [TrailNode] { nodes.filter { $0.kind == .item && $0.state != .replaced } }
    public var hasPlan: Bool { nodes.contains { $0.kind == .item } }
    public var subagents: [TrailNode] { nodes.filter { $0.kind == .subagent } }

    /// A phase or the whole turn takes its state from what is inside.
    public func state(of node: TrailNode) -> TrailState {
        guard node.kind == .phase else { return node.state }
        let inner = children(of: node.id).filter { $0.state != .replaced }
        if inner.isEmpty { return .pending }
        if inner.contains(where: { $0.state == .failed }) { return .failed }
        if inner.allSatisfy({ $0.state == .done }) { return .done }
        if inner.contains(where: { $0.state == .running || $0.state == .done }) { return .running }
        return .pending
    }

    public var isRunning: Bool { outcome == .running }

    /// How many of the planned items are done, or of the steps when there is no plan.
    public var progress: (done: Int, total: Int) {
        let planned = items
        if !planned.isEmpty { return (planned.filter { $0.state == .done }.count, planned.count) }
        let all = steps
        return (all.filter { $0.state == .done }.count, all.count)
    }

    /// One line for places with room for no more: the menu bar, a notification, the live view.
    public var headline: String {
        if isRunning {
            if let step = steps.last(where: { $0.state == .running }) { return step.title }
            if let item = items.first(where: { $0.state == .running }) { return item.title }
            return String(localized: "Thinking…")
        }
        switch outcome {
        case .cancelled: return String(localized: "Stopped")
        case .failed: return failure ?? String(localized: "Something went wrong")
        default: return TrailText.firstSentence(answer, limit: 140)
        }
    }

    public var duration: TimeInterval? { endedAt.map { $0.timeIntervalSince(startedAt) } }

    /// A question with a plain answer needs no tree.
    public var isSimple: Bool {
        !hasPlan && subagents.isEmpty && steps.count <= 1
    }
}

public enum TrailText {
    /// A question split for display: its first sentence as a title, and whatever follows. Nothing is cut or shortened.
    public static func split(_ text: String) -> (title: String, rest: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var end = trimmed.endIndex
        if let newline = trimmed.firstIndex(of: "\n") { end = min(end, newline) }
        for stop in [". ", "? ", "! "] {
            if let range = trimmed.range(of: stop) { end = min(end, trimmed.index(after: range.lowerBound)) }
        }
        let title = String(trimmed[..<end]).trimmingCharacters(in: .whitespaces)
        let rest = String(trimmed[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (title, rest)
    }

    /// The first sentence of a text, cut at `limit` characters.
    public static func firstSentence(_ text: String, limit: Int = 120) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var end = trimmed.endIndex
        if let newline = trimmed.firstIndex(of: "\n") { end = min(end, newline) }
        if let stop = trimmed.range(of: ". ") { end = min(end, trimmed.index(after: stop.lowerBound)) }
        let sentence = String(trimmed[..<end]).trimmingCharacters(in: .whitespaces)
        guard sentence.count > limit else { return sentence }
        return String(sentence.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
