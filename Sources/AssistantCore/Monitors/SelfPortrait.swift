import Foundation

/// What the assistant knows about itself right now, gathered from what is true on this Mac instead of from its instructions.
/// The app writes it as things change, and the assistant reads it with `self_status`.
public struct SelfPortrait: Codable, Equatable, Sendable {
    public var version = ""
    public var mode = ""
    public var modeMeaning = ""
    public var model: String?
    public var runningNow: [String] = []
    public var waitingForUser: [String] = []
    public var spentToday = 0.0
    public var spendingLimit = 0
    public var lackingPermissions: [String] = []
    public var recentFailures: [String] = []
    public var written = Date()
    public init() {}

    public static var defaultFile: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Self.json") }
    public static func load(_ file: URL = SelfPortrait.defaultFile) -> SelfPortrait? { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(SelfPortrait.self, from: $0) } }
    public func save(_ file: URL = SelfPortrait.defaultFile) throws { try JSONEncoder().encode(self).write(to: file, options: .atomic) }

    /// Everything, for the assistant to read when it needs to know.
    public func full(monitors: [MonitorReport], tools: [ExtensionInfo], record: [String: ToolRecord.Entry], knowledge: (notes: Int, topics: Int, sources: Int)?, materials: Int) -> JSONValue {
        let seconds = Date().timeIntervalSince(written)
        return [
            "version": .string(version), "mode": .string(mode), "what_the_mode_allows": .string(modeMeaning), "model": model.map { .string($0) } ?? .null,
            "as_of": .string(seconds < 180 ? "now" : "\(Int(seconds / 60)) minutes ago; the app may be closed"),
            "working_on": .array(runningNow.map { .string($0) }), "waiting_for_the_user": .array(waitingForUser.map { .string($0) }),
            "spending": ["today_usd": .number((spentToday * 100).rounded() / 100), "daily_limit_usd": spendingLimit == 0 ? "none" : .number(Double(spendingLimit))],
            "missing_permissions": .array(lackingPermissions.map { .string($0) }),
            "memory": knowledge.map { ["facts": .number(Double($0.notes)), "topics": .number(Double($0.topics)), "archived_conversations_and_materials": .number(Double($0.sources))] } ?? .null,
            "materials": .number(Double(materials)),
            "tools_you_made": .array(tools.map { info in
                let entry = record[info.id]
                return ["id": .string(info.id), "description": .string(info.manifest?.description ?? ""), "valid": .bool(info.isValid), "runs": .number(Double(entry?.runs ?? 0)),
                        "failures": .number(Double(entry?.failures ?? 0)), "last_error": entry?.lastError.map { .string($0) } ?? .null]
            }),
            "monitors": .array(monitors.map { report in
                ["name": .string(report.name), "result": .string(report.line), "could_not_check": .bool(report.failed),
                 "findings": .array(report.findings.map { ["severity": .string($0.severity.rawValue), "what": .string($0.title), "detail": .string($0.detail), "suggested_repair": $0.repair.map { .string($0) } ?? .null] })]
            }),
            "recent_failures": .array(recentFailures.map { .string($0) }),
        ]
    }

    /// The few lines every conversation starts with.
    public func brief(findings: [Finding], madeTools: Int) -> String {
        var lines = ["Mac Assistant \(version), mode: \(mode)."]
        if spendingLimit > 0 { lines.append("Spending today: US$ \(String(format: "%.2f", spentToday)) of \(spendingLimit).") }
        if !lackingPermissions.isEmpty { lines.append("macOS has not allowed: \(lackingPermissions.joined(separator: ", ")). Say so when a request needs it.") }
        if madeTools > 0 { lines.append("You have made \(madeTools) tools of your own; they are in your tool list with names starting my_.") }
        for finding in findings.filter({ $0.severity != .note }).prefix(4) { lines.append("Known problem: \(finding.title).") }
        return lines.joined(separator: "\n")
    }
}
