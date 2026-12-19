import Foundation

/// Turns the agent's stream of updates (Agent Client Protocol `session/update`) into a `Trail`.
///
/// What the protocol tells us, and what is inferred here:
/// - The plan comes from the agent's `todo` tool (phases with items) and from `plan` updates (the state of each item).
///   Both are real events.
/// - A step or a thought is attached to the plan item that was running when it happened. The protocol does not link
///   them, so this is by time, and it is only a guess when two items overlap.
/// - Subagents come from `task` calls and the `progress` the agent reports about them.
public struct TrailBuilder: Equatable, Sendable {
    public private(set) var turns: [TrailTurn] = []

    private var phaseOfItem: [String: String] = [:]
    private var hiddenTools: Set<String> = []
    private var lastWasMessage = false
    private var costAtTurnStart = 0.0
    private var lastCostTotal = 0.0

    public init() {}

    /// Continues a trail saved earlier. Whatever was still running then was cut short.
    public init(turns: [TrailTurn]) {
        self.turns = turns
        if turns.last?.isRunning == true { endTurn(.cancelled, at: turns.last?.startedAt ?? Date()) }
    }

    /// What the agent said it spent so far in its current session.
    var costTotal: Double { lastCostTotal }

    /// A new agent session counts its spend from zero again.
    mutating func resetCost() {
        lastCostTotal = 0
        costAtTurnStart = 0
    }

    public var current: TrailTurn? { turns.last }

    // MARK: Turns

    public mutating func beginTurn(goal: String, at date: Date = Date()) {
        phaseOfItem = [:]
        hiddenTools = []
        lastWasMessage = false
        costAtTurnStart = lastCostTotal
        turns.append(TrailTurn(id: UUID(), goal: goal, startedAt: date, endedAt: nil, outcome: .running, failure: nil, nodes: []))
    }

    public mutating func endTurn(_ outcome: TrailTurn.Outcome = .finished, failure: String? = nil, at date: Date = Date()) {
        guard !turns.isEmpty else { return }
        let last = turns.count - 1
        turns[last].outcome = outcome
        turns[last].failure = failure
        turns[last].endedAt = date
        for index in turns[last].nodes.indices {
            let node = turns[last].nodes[index]
            guard node.state == .running else { continue }
            switch outcome {
            case .finished, .running:
                // Subagents can go on after the turn closes; the rest is over.
                if node.kind != .subagent {
                    turns[last].nodes[index].state = .done
                    turns[last].nodes[index].ended = date
                }
            case .cancelled, .failed:
                if node.kind == .item {
                    turns[last].nodes[index].state = .pending
                } else {
                    turns[last].nodes[index].state = .failed
                    turns[last].nodes[index].detail = outcome == .cancelled ? "Stopped" : failure
                    turns[last].nodes[index].ended = date
                }
            }
        }
    }

    // MARK: Events

    public mutating func apply(_ update: JSONValue, at date: Date = Date()) {
        guard let kind = update["sessionUpdate"]?.string else { return }
        if turns.isEmpty { beginTurn(goal: "", at: date) }
        switch kind {
        case "agent_message_chunk":
            if let chunk = update["content"]?["text"]?.string { say(chunk, at: date) }
            return
        case "agent_thought_chunk":
            if let chunk = update["content"]?["text"]?.string { think(chunk, id: update["messageId"]?.string, at: date) }
        case "tool_call":
            toolCall(update, at: date)
        case "tool_call_update":
            toolUpdate(update, at: date)
        case "plan":
            if let entries = update["entries"]?.array {
                let wanted = entries.compactMap { entry -> Wanted? in
                    guard let content = entry["content"]?.string else { return nil }
                    return Wanted(content: content, phase: phaseOfItem[content], state: Self.itemState(entry["status"]?.string))
                }
                sync(wanted, replaceMissing: true, at: date)
            }
        case "usage_update":
            usage(update)
        default:
            return
        }
        lastWasMessage = false
    }

    /// The next words are a message of their own, although nothing happened in between.
    mutating func startNewMessage() { lastWasMessage = false }

    // MARK: Speech and thought

    private mutating func say(_ chunk: String, at date: Date) {
        let continuing = lastWasMessage
        mutate { turn in
            if continuing, let index = turn.nodes.lastIndex(where: { $0.kind == .say }) {
                turn.nodes[index].detail = (turn.nodes[index].detail ?? "") + chunk
                turn.nodes[index].title = TrailText.firstSentence(turn.nodes[index].detail ?? "")
            } else {
                turn.nodes.append(TrailNode(id: "say:\(turn.nodes.count)", parent: Self.activeItem(in: turn), kind: .say,
                                            title: TrailText.firstSentence(chunk), state: .done, detail: chunk, started: date))
            }
        }
        lastWasMessage = true
    }

    private mutating func think(_ chunk: String, id: String?, at date: Date) {
        mutate { turn in
            let nodeID = "thought:\(id ?? String(turn.nodes.count))"
            if let index = turn.nodes.firstIndex(where: { $0.id == nodeID }) {
                turn.nodes[index].detail = (turn.nodes[index].detail ?? "") + chunk
                turn.nodes[index].title = TrailText.firstSentence(turn.nodes[index].detail ?? "", limit: 140)
            } else {
                turn.nodes.append(TrailNode(id: nodeID, parent: Self.activeItem(in: turn), kind: .thought,
                                            title: TrailText.firstSentence(chunk, limit: 140), state: .done, detail: chunk, started: date))
            }
        }
    }

    // MARK: Tools

    private mutating func toolCall(_ update: JSONValue, at date: Date) {
        guard let id = update["toolCallId"]?.string else { return }
        let name = update["name"]?.string
        if name == "todo" {
            hiddenTools.insert(id)
            todo(update["rawInput"], at: date)
            return
        }
        let title = update["title"]?.string ?? name ?? "Working…"
        mutate { turn in
            turn.nodes.append(TrailNode(id: id, parent: Self.activeItem(in: turn), kind: .step, title: title,
                                        state: Self.toolState(update["status"]?.string), toolKind: update["kind"]?.string, started: date))
            guard name == "task" else { return }
            for task in update["rawInput"]?["tasks"]?.array ?? [] {
                guard let taskName = task["name"]?.string else { continue }
                turn.nodes.append(TrailNode(id: "\(id)/\(taskName)", parent: id, kind: .subagent, title: taskName, state: .pending, started: date,
                                            subagent: SubagentInfo(agent: task["agent"]?.string ?? "", assignment: task["task"]?.string ?? "",
                                                                   toolCount: 0, tokens: 0, cost: 0)))
            }
        }
    }

    private mutating func toolUpdate(_ update: JSONValue, at date: Date) {
        guard let id = update["toolCallId"]?.string, !hiddenTools.contains(id) else { return }
        mutate { turn in
            guard let index = turn.nodes.firstIndex(where: { $0.id == id }) else { return }
            if let status = update["status"]?.string {
                turn.nodes[index].state = Self.toolState(status)
                if status == "completed" || status == "failed" { turn.nodes[index].ended = date }
                if Self.wasSkipped(update) { turn.nodes[index].state = .replaced } else if status == "failed" { turn.nodes[index].detail = Self.failureLine(update["rawOutput"]) }
            }
            if let title = update["title"]?.string, !title.isEmpty { turn.nodes[index].title = title }
            for id in Self.materials(in: update) where turn.materials?.contains(id) != true { turn.materials = (turn.materials ?? []) + [id] }
            let details = update["rawOutput"]?["details"]
            if let count = details?["fileCount"]?.int { turn.nodes[index].produced = count == 1 ? "1 file" : "\(count) files" }
            for progress in details?["progress"]?.array ?? [] {
                guard let name = progress["id"]?.string else { continue }
                let nodeID = "\(id)/\(name)"
                let state = Self.subagentState(progress["status"]?.string)
                let info = SubagentInfo(
                    agent: progress["agent"]?.string ?? "",
                    assignment: progress["assignment"]?.string ?? progress["task"]?.string ?? "",
                    toolCount: progress["toolCount"]?.int ?? 0,
                    tokens: progress["tokens"]?.int ?? 0,
                    cost: progress["cost"]?.double ?? 0,
                    model: progress["resolvedModel"]?.string,
                    lastTool: progress["recentTools"]?.array?.last?["tool"]?.string)
                if let sub = turn.nodes.firstIndex(where: { $0.id == nodeID }) {
                    turn.nodes[sub].state = state
                    turn.nodes[sub].subagent = info
                    if state == .done || state == .failed, turn.nodes[sub].ended == nil { turn.nodes[sub].ended = date }
                } else {
                    turn.nodes.append(TrailNode(id: nodeID, parent: id, kind: .subagent, title: name, state: state,
                                                started: date, ended: state == .done ? date : nil, subagent: info))
                }
            }
        }
    }

    // MARK: Plan

    private struct Wanted {
        var content: String
        var phase: String?
        var state: TrailState?
    }

    /// The `todo` tool declares phases and their items.
    private mutating func todo(_ input: JSONValue?, at date: Date) {
        guard let list = input?["list"]?.array else { return }
        var wanted: [Wanted] = []
        for entry in list {
            guard let phase = entry["phase"]?.string else { continue }
            for item in entry["items"]?.array ?? [] {
                let text = item.string ?? item["content"]?.string ?? item["text"]?.string ?? item["title"]?.string ?? item["task"]?.string
                guard let text else { continue }
                phaseOfItem[text] = phase
                wanted.append(Wanted(content: text, phase: phase, state: nil))
            }
        }
        sync(wanted, replaceMissing: true, at: date)
    }

    /// Brings the plan in the trail in line with what the agent now says. Items it no longer lists, and had not finished, were replaced.
    private mutating func sync(_ wanted: [Wanted], replaceMissing: Bool, at date: Date) {
        mutate { turn in
            let reason = turn.nodes.last { $0.kind == .thought }.map(\.title)
            for want in wanted {
                let id = "item:\(want.content)"
                var parent: String?
                if let phase = want.phase {
                    parent = "phase:\(phase)"
                    if turn.node(parent!) == nil {
                        turn.nodes.append(TrailNode(id: parent!, parent: nil, kind: .phase, title: phase, state: .pending, started: date))
                    }
                }
                if let index = turn.nodes.firstIndex(where: { $0.id == id }) {
                    if let state = want.state {
                        turn.nodes[index].state = state
                        if state == .running, turn.nodes[index].started == nil { turn.nodes[index].started = date }
                        if state == .done, turn.nodes[index].ended == nil { turn.nodes[index].ended = date }
                    } else if turn.nodes[index].state == .replaced {
                        turn.nodes[index].state = .pending
                    }
                    if turn.nodes[index].state != .replaced { turn.nodes[index].detail = nil }
                } else {
                    let state = want.state ?? .pending
                    turn.nodes.append(TrailNode(id: id, parent: parent, kind: .item, title: want.content, state: state,
                                                started: state == .running ? date : nil, ended: state == .done ? date : nil))
                }
            }
            guard replaceMissing else { return }
            let keep = Set(wanted.map { "item:\($0.content)" })
            for index in turn.nodes.indices where turn.nodes[index].kind == .item && !keep.contains(turn.nodes[index].id) {
                let state = turn.nodes[index].state
                if state != .done && state != .replaced {
                    turn.nodes[index].state = .replaced
                    turn.nodes[index].detail = reason
                }
            }
        }
    }

    // MARK: Usage

    private mutating func usage(_ update: JSONValue) {
        let amount = update["cost"]?["amount"]?.double
        let base = costAtTurnStart
        mutate { turn in
            turn.contextUsed = update["used"]?.int
            turn.contextSize = update["size"]?.int
            if let amount { turn.cost = max(0, amount - base) }
        }
        if let amount { lastCostTotal = amount }
    }

    // MARK: Helpers

    private mutating func mutate(_ body: (inout TrailTurn) -> Void) {
        guard !turns.isEmpty else { return }
        body(&turns[turns.count - 1])
    }

    /// The plan item that is running now: where new steps and thoughts belong.
    private static func activeItem(in turn: TrailTurn) -> String? {
        turn.nodes.last { $0.kind == .item && $0.state == .running }?.id
    }

    private static func itemState(_ status: String?) -> TrailState {
        switch status {
        case "in_progress": .running
        case "completed": .done
        default: .pending
        }
    }

    private static func toolState(_ status: String?) -> TrailState {
        switch status {
        case "completed": .done
        case "failed": .failed
        default: .running
        }
    }

    private static func subagentState(_ status: String?) -> TrailState {
        switch status {
        case "completed": .done
        case "failed", "aborted", "cancelled": .failed
        case "running": .running
        default: .pending
        }
    }

    private static let material = try! NSRegularExpression(pattern: #"\\?"material_id\\?"\s*:\s*\\?"(m-[0-9a-f]{8})\\?""#)

    /// The tools that make something answer with its "material_id". Lists of materials use "id", so looking something up shows no card.
    private static func materials(in update: JSONValue) -> [String] {
        guard update["status"]?.string == "completed" else { return [] }
        return (update["rawOutput"]?["content"]?.array ?? []).compactMap { $0["text"]?.string }.flatMap { text in
            material.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
        }
    }

    /// The engine drops a step that something else overtook, such as waiting for work that just ended. Nothing went wrong there.
    static func wasSkipped(_ update: JSONValue) -> Bool {
        update["status"]?.string == "failed" && update["rawOutput"]?["content"]?[0]?["text"]?.string?.hasPrefix("Skipped due to ") == true
    }

    static func failureLine(_ output: JSONValue?) -> String? {
        guard let text = output?["content"]?[0]?["text"]?.string else { return nil }
        let line = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty && !$0.hasPrefix("[exit code") && !$0.hasPrefix("Original command:") }
        return line.map { String($0.prefix(240)) }
    }
}
