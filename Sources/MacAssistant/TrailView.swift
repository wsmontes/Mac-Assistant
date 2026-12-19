import AssistantCore
import SwiftUI

// The conversation as a trail. Each thing you asked stays at the top while it is worked on, the answer comes first
// once it is done, and the work (plan, steps, thoughts, subagents) is a tree you open when you want it.
//
// Rules for the look: one type family (the system's), few sizes, nothing is cut short with "…", and the only
// colour that means anything is the accent.

struct TrailView: View {
    @Environment(AgentSession.self) private var agent
    /// Older turns the user unfolded.
    @State private var opened: Set<UUID> = []
    /// The latest turn, if the user folded it.
    @State private var folded: Set<UUID> = []

    private var turns: [TrailTurn] { agent.trail.turns }

    private func isExpanded(_ turn: TrailTurn) -> Bool {
        turn.id == turns.last?.id ? !folded.contains(turn.id) : opened.contains(turn.id)
    }

    private func toggle(_ turn: TrailTurn) {
        withAnimation(.easeOut(duration: 0.2)) {
            if turn.id == turns.last?.id {
                if folded.contains(turn.id) { folded.remove(turn.id) } else { folded.insert(turn.id) }
            } else {
                if opened.contains(turn.id) { opened.remove(turn.id) } else { opened.insert(turn.id) }
            }
        }
    }

    /// Approvals and blocks that belong to the turn in progress.
    private var needsYou: [AgentEntry] {
        guard let last = agent.entries.lastIndex(where: { $0.kind == .user }) else { return [] }
        return agent.entries[last...].filter { $0.kind == .permission || $0.kind == .notice }
    }

    private var scrollKey: String {
        let last = turns.last
        return "\(last?.nodes.count ?? 0)-\(last?.answer.count ?? 0)-\(last?.outcome.rawValue ?? "")-\(needsYou.count)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    ForEach(turns) { turn in
                        Section {
                            TurnBody(turn: turn, expanded: isExpanded(turn))
                                .padding(.top, 6).padding(.bottom, 30)
                        } header: {
                            TurnHeader(turn: turn, expanded: isExpanded(turn)) { toggle(turn) }
                        }
                    }
                    ForEach(needsYou) { entry in MessageView(entry: entry).padding(.bottom, 14) }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: 720).frame(maxWidth: .infinity)
                .padding(.horizontal, 28).padding(.bottom, 20)
            }
            .onChange(of: scrollKey) { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom") } }
            .onAppear {
                if ProcessInfo.processInfo.environment["ASSISTANT_PREVIEW_OPEN"] != nil { opened = Set(turns.map(\.id)) }
            }
        }
    }
}

// MARK: - A turn

/// What you asked, as its first sentence, kept in view while the work happens.
private struct TurnHeader: View {
    let turn: TrailTurn
    let expanded: Bool
    let toggle: () -> Void

    private var question: (title: String, rest: String) {
        TrailText.split(turn.goal.components(separatedBy: "\n\nAttached:\n")[0])
    }

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .top, spacing: 12) {
                TurnMark(turn: turn).padding(.top, 2)
                Text(question.title.isEmpty ? " " : question.title)
                    .font(.system(size: 15, weight: .semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if turn.isRunning { Text(turn.startedAt, style: .timer) }
                    else if let duration = turn.duration { Text(TrailFormat.duration(duration)) }
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary).padding(.top, 3)
            }
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.background)
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
        .accessibilityHint(expanded ? String(localized: "Folds this part of the conversation") : String(localized: "Unfolds this part of the conversation"))
    }
}

private struct TurnBody: View {
    let turn: TrailTurn
    let expanded: Bool
    @State private var showTrail = false
    @State private var detail = false

    private var question: (title: String, rest: String) {
        TrailText.split(turn.goal.components(separatedBy: "\n\nAttached:\n")[0])
    }

    /// What a folded turn says: the first sentence of the answer, whole.
    private var foldedLine: String {
        turn.isRunning || turn.answer.isEmpty ? turn.headline : TrailText.split(turn.answer).title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !expanded {
                if !foldedLine.isEmpty { RichText(text: foldedLine, font: .callout, color: .secondary) }
            } else {
                if !question.rest.isEmpty { RichText(text: question.rest, font: .callout, color: .secondary) }
                if turn.isRunning { running } else { finished }
            }
        }
        .padding(.leading, 28)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var running: some View {
        VStack(alignment: .leading, spacing: 14) {
            if turn.traceNodes.isEmpty {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Thinking…").foregroundStyle(.secondary) }
            } else {
                TrailTree(turn: turn, detail: detail)
            }
            if let said = turn.answerNode?.detail { RichText(text: said) }
            if let made = turn.materials { MaterialCards(ids: made) }
        }
    }

    private var finished: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !turn.answer.isEmpty { RichText(text: turn.answer) }
            else if turn.outcome == .cancelled { Label(String(localized: "Stopped"), systemImage: "stop.circle").foregroundStyle(.secondary) }
            else if let failure = turn.failure { Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
            if let made = turn.materials { MaterialCards(ids: made) }
            if !turn.traceNodes.isEmpty {
                Button { withAnimation(.easeOut(duration: 0.18)) { showTrail.toggle() } } label: {
                    HStack(spacing: 6) {
                        Text(summary).font(.callout).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(showTrail ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showTrail {
                    TrailTree(turn: turn, detail: detail)
                    Button(detail ? String(localized: "Hide thinking and details") : String(localized: "Show thinking and details")) { withAnimation { detail.toggle() } }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var summary: String {
        var parts: [String] = []
        let count = turn.steps.count
        if count > 0 { parts.append((count == 1 ? String(localized: "1 step") : String(localized: "\(count) steps"))) }
        if !turn.subagents.isEmpty { parts.append(turn.subagents.count == 1 ? String(localized: "1 subagent") : String(localized: "\(turn.subagents.count) subagents")) }
        let failed = turn.steps.filter { $0.state == .failed }.count
        if failed > 0 { parts.append(String(localized: "\(failed) failed")) }
        if let cost = turn.cost, cost >= 0.005 { parts.append(String(format: "$%.2f", cost)) }
        return parts.isEmpty ? String(localized: "Details") : parts.joined(separator: " · ")
    }
}

/// Text with Markdown, wrapped in full.
private struct RichText: View {
    let text: String
    var font: Font = .body
    var color: Color = .primary

    var body: some View {
        RichTextView(text: text, font: font, color: color)
    }
}

// MARK: - The tree

/// Plan, steps, thoughts and subagents of one turn. In the map view only what matters now is open.
private struct TrailTree: View {
    let turn: TrailTurn
    let detail: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(turn.traceChildren(of: nil)) { node in
                NodeView(turn: turn, node: node, detail: detail)
            }
        }
    }
}

private struct NodeView: View {
    let turn: TrailTurn
    let node: TrailNode
    let detail: Bool

    private var children: [TrailNode] {
        let all = turn.traceChildren(of: node.id)
        if detail { return all }
        switch node.kind {
        case .phase: return all
        case .item:
            // A running item shows its work. A finished one shows only what went wrong, and its subagents.
            if node.state == .running { return all.filter { $0.kind == .step || $0.kind == .subagent } }
            return all.filter { $0.state == .failed || $0.kind == .subagent }
        default: return all
        }
    }

    private var hiddenSteps: Int {
        guard node.kind == .item, !detail, node.state != .running else { return 0 }
        return turn.traceChildren(of: node.id).filter { $0.kind == .step && $0.state != .failed }.count
    }

    var body: some View {
        switch node.kind {
        case .phase: phase
        case .item: item
        case .step: step
        case .thought: if detail { ThoughtLine(text: node.detail ?? node.title) }
        case .say: if detail { RichText(text: node.detail ?? node.title, font: .callout, color: .secondary) }
        case .subagent: subagent
        }
    }

    // MARK: Kinds

    private var phase: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                StateGlyph(state: turn.state(of: node))
                Text(node.title).font(.callout.weight(.semibold))
            }
            childViews.padding(.leading, 22)
        }
    }

    private var item: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StateGlyph(state: node.state)
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.title).font(.callout)
                        .strikethrough(node.state == .replaced)
                        .foregroundStyle(node.state == .pending || node.state == .replaced ? .tertiary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if hiddenSteps > 0 {
                        Text(hiddenSteps == 1 ? String(localized: "1 step") : String(localized: "\(hiddenSteps) steps")).font(.caption).foregroundStyle(.tertiary)
                    }
                }
            }
            if node.state == .replaced, let reason = node.detail, !reason.isEmpty {
                Text("Changed course: \(reason)").font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 22)
            }
            childViews.padding(.leading, 22)
        }
    }

    @ViewBuilder private var step: some View {
        let subagents = turn.traceChildren(of: node.id).filter { $0.kind == .subagent }
        let isTask = !subagents.isEmpty
        let showsRow = !isTask || detail || node.state == .failed
        if showsRow {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    StateGlyph(state: node.state)
                    Text(TrailLabel.step(node)).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if let produced = node.produced { Text(produced).font(.caption).foregroundStyle(.tertiary) }
                    if let duration = node.duration, duration >= 1 {
                        Text(TrailFormat.duration(duration)).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                }
                if node.state == .failed, let reason = node.detail {
                    Text(reason).font(.caption).foregroundStyle(.red.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true).padding(.leading, 22)
                }
            }
        }
        if isTask { childViews.padding(.leading, showsRow ? 22 : 0) }
    }

    private var subagent: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StateGlyph(state: node.state)
                Text(node.title).font(.callout)
                if let info = node.subagent, !info.agent.isEmpty {
                    Text(info.agent).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .overlay(Capsule().strokeBorder(.primary.opacity(0.18)))
                }
                Spacer(minLength: 8)
                if let info = node.subagent { Text(subagentMeta(info)).font(.caption).foregroundStyle(.tertiary) }
            }
            if detail, let info = node.subagent, !info.assignment.isEmpty {
                Text(info.assignment).font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 22)
            }
        }
    }

    private func subagentMeta(_ info: SubagentInfo) -> String {
        var parts: [String] = []
        if info.toolCount > 0 { parts.append(info.toolCount == 1 ? String(localized: "1 tool") : String(localized: "\(info.toolCount) tools")) }
        if info.tokens > 0 { parts.append(info.tokens >= 1000 ? "\(info.tokens / 1000)k tokens" : "\(info.tokens) tokens") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var childViews: some View {
        ForEach(children) { child in NodeView(turn: turn, node: child, detail: detail) }
    }
}

/// What the agent thought. Its first sentence, and the rest when you ask, so nothing is cut off.
private struct ThoughtLine: View {
    let text: String
    @State private var open = false

    private var parts: (title: String, rest: String) { TrailText.split(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(parts.title).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if open, !parts.rest.isEmpty {
                Text(parts.rest).font(.callout).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
            if !parts.rest.isEmpty {
                Button(open ? String(localized: "Less") : String(localized: "More")) { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(0.14)).frame(width: 1) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Thought: \(text)")
    }
}

// MARK: - Marks

/// One mark per state. The shape says it, so colour is not needed to read it.
private struct StateGlyph: View {
    let state: TrailState

    var body: some View {
        Group {
            switch state {
            case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
            case .running: Image(systemName: "circle.dotted").foregroundStyle(.tint).symbolEffect(.pulse)
            case .done: Image(systemName: "checkmark").foregroundStyle(.secondary)
            case .failed: Image(systemName: "xmark").foregroundStyle(.red)
            case .replaced: Image(systemName: "minus").foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 10, weight: .semibold))
        .frame(width: 14)
        .accessibilityLabel(label)
    }

    private var label: String {
        switch state {
        case .pending: String(localized: "Waiting")
        case .running: String(localized: "In progress")
        case .done: String(localized: "Done")
        case .failed: String(localized: "Failed")
        case .replaced: String(localized: "Changed course")
        }
    }
}

/// Beside each question: a ring when there is a plan or several steps, a single symbol when there is not.
private struct TurnMark: View {
    let turn: TrailTurn

    var body: some View {
        if turn.items.count > 1 || turn.steps.count > 1 {
            TrailRing(turn: turn, size: 16)
        } else {
            Group {
                if turn.isRunning { Image(systemName: "circle.dotted").foregroundStyle(.tint).symbolEffect(.pulse) }
                else {
                    switch turn.outcome {
                    case .cancelled: Image(systemName: "stop.circle").foregroundStyle(.secondary)
                    case .failed: Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    default: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                    }
                }
            }
            .font(.system(size: 15, weight: .regular)).frame(width: 16, height: 16)
            .accessibilityLabel(turn.isRunning ? String(localized: "Working") : String(localized: "Finished"))
        }
    }
}

/// A turn at a glance: one segment per planned item, or per step when there is no plan.
struct TrailRing: View {
    let turn: TrailTurn
    var size: CGFloat = 16

    private var segments: [TrailState] {
        var states = turn.items.isEmpty ? turn.steps.map(\.state) : turn.items.map(\.state)
        if states.isEmpty { states = [turn.isRunning ? .running : (turn.outcome == .failed ? .failed : .done)] }
        guard states.count > 12 else { return states }
        // Past twelve, group so the ring stays readable.
        let size = Int((Double(states.count) / 12).rounded(.up))
        return stride(from: 0, to: states.count, by: size).map { start in
            let group = states[start..<min(start + size, states.count)]
            if group.contains(.failed) { return .failed }
            if group.allSatisfy({ $0 == .done }) { return .done }
            if group.contains(.running) || group.contains(.done) { return .running }
            return .pending
        }
    }

    private var finishedWell: Bool { !turn.isRunning && turn.outcome == .finished && segments.allSatisfy { $0 == .done } }

    var body: some View {
        let states = segments
        Canvas { context, canvas in
            let line: CGFloat = max(2, size / 8)
            let radius = (min(canvas.width, canvas.height) - line) / 2
            let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
            let gap = states.count > 1 && !finishedWell ? 0.3 : 0.0
            let span = (2 * Double.pi) / Double(states.count)
            for (index, state) in states.enumerated() {
                let start = -Double.pi / 2 + span * Double(index) + gap / 2
                let end = -Double.pi / 2 + span * Double(index + 1) - gap / 2
                var path = Path()
                path.addArc(center: center, radius: radius, startAngle: .radians(start), endAngle: .radians(end), clockwise: false)
                context.stroke(path, with: .color(color(state)), style: StrokeStyle(lineWidth: line, lineCap: .round))
            }
        }
        .frame(width: size, height: size)
        .overlay {
            if finishedWell { Image(systemName: "checkmark").font(.system(size: size * 0.42, weight: .bold)).foregroundStyle(.primary.opacity(0.55)) }
        }
        .accessibilityElement()
        .accessibilityLabel(accessibility)
    }

    private func color(_ state: TrailState) -> Color {
        switch state {
        case .done: .primary.opacity(0.55)
        case .running: .accentColor
        case .failed: .red
        case .pending, .replaced: .primary.opacity(0.13)
        }
    }

    private var accessibility: String {
        let progress = turn.progress
        var text = turn.isRunning ? String(localized: "Working") : (turn.outcome == .finished ? String(localized: "Finished") : turn.outcome == .cancelled ? String(localized: "Stopped") : String(localized: "Failed"))
        if progress.total > 1 { text += String(localized: ", \(progress.done) of \(progress.total) done") }
        return text
    }
}

// MARK: - Words

enum TrailFormat {
    static func duration(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds.rounded())
        if whole < 60 { return "\(max(whole, 1)) s" }
        return "\(whole / 60) min \(whole % 60) s"
    }
}

/// A step in plain words, instead of the raw command or tool title.
enum TrailLabel {
    static func step(_ node: TrailNode) -> String {
        let title = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
        func name(_ path: String) -> String {
            let withoutRange = path.split(separator: ":", maxSplits: 1).first.map(String.init) ?? path
            return (withoutRange as NSString).lastPathComponent
        }
        if title.hasPrefix("read: ") { return String(localized: "Read \(name(String(title.dropFirst(6))))") }
        if title.hasPrefix("glob: ") { return String(localized: "Listed \(String(title.dropFirst(6)))") }
        if title.hasPrefix("grep: ") { return String(localized: "Searched \(String(title.dropFirst(6)))") }
        if title.hasPrefix("edit: ") || title.hasPrefix("write: ") {
            let rest = title.drop { $0 != ":" }.dropFirst().trimmingCharacters(in: .whitespaces)
            return String(localized: "Edited \(name(rest))")
        }
        if title.hasPrefix("$ ") {
            let command = title.dropFirst(2).split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            return String(localized: "Ran \(command)")
        }
        if title == "task" { return String(localized: "Started subagents") }
        return friendlyStep(title)
    }
}
