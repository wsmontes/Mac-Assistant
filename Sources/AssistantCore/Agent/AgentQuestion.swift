import Foundation

/// A question OMP puts to the user as a form (ACP `elicitation/create`).
///
/// OMP asks for most approvals with `session/request_permission`, but some tools (running code with `eval`, which is how it
/// drives the computer and the browser) ask with a form instead. A client that does not declare forms gets no question at
/// all: OMP treats the silence as "denied by user".
enum AgentQuestion {
    /// Permission to use a tool. Goes through the same rules and buttons as every other approval.
    case approval(ToolCallInfo, [PermissionOption])
    /// Anything else, with the answer to send back.
    case other(reply: JSONValue)

    static let declined: JSONValue = ["action": "decline"]
    static let askInText = "No form can be shown here. Ask this question as plain text in your reply and end your turn; the user will answer there."

    init(_ params: JSONValue) {
        let message = params["message"]?.string ?? ""
        let properties = params["requestedSchema"]?["properties"]?.object ?? [:]

        // Approvals are one field named "value" whose choices include a plain yes and a plain no.
        let choices = (properties["value"]?["enum"]?.array ?? []).compactMap(\.string)
        let prefix = "Allow tool: "
        if message.hasPrefix(prefix), choices.contains("Deny"), let yes = choices.first(where: { $0 == "Approve" || $0 == "Approve Once" }) {
            let parts = message.dropFirst(prefix.count).split(separator: "\n", maxSplits: 1).map(String.init)
            let tool = parts.first ?? "tool", details = parts.count > 1 ? parts[1] : ""
            var options = [PermissionOption(id: yes, name: "Allow once", kind: "allow_once")]
            // Choices that grant a whole folder, or forever, are left out: the app never offers them.
            if let session = choices.first(where: { $0.hasSuffix("for this session") }) {
                options.append(PermissionOption(id: session, name: "Allow for this chat", kind: "allow_always"))
            }
            options.append(PermissionOption(id: "Deny", name: "Deny", kind: "reject_once"))
            self = .approval(Self.call(tool: tool, details: details), options)
            return
        }
        // Declining a single value means "no answer", and OMP carries on. Declining a whole form ends the assistant's turn
        // without a word, so forms are answered with a request to ask in text.
        if properties.isEmpty || properties["value"] != nil {
            self = .other(reply: Self.declined)
            return
        }
        let free = properties.filter { $0.value["type"]?.string == "string" && $0.value["oneOf"] == nil && $0.value["enum"] == nil }
        self = .other(reply: ["action": "accept", "content": .object(free.mapValues { _ in .string(Self.askInText) })])
    }

    /// Says what the tool does in the terms the rules understand. The text of a document being written is not a command, so only
    /// a program is ever judged as one.
    static func call(tool: String, details: String) -> ToolCallInfo {
        let id = UUID().uuidString
        func values(_ label: String) -> [String] {
            let head = details.components(separatedBy: "\nContent:\n")[0]
            return head.split(separator: "\n").filter { $0.hasPrefix(label) }.map { $0.dropFirst(label.count).trimmingCharacters(in: .whitespaces) }
        }
        switch tool {
        case "eval":
            return ToolCallInfo(id: id, title: "\(tool): \(details)", kind: "execute", rawInput: ["code": .string(details)])
        case "write", "edit", "apply_patch", "ast_edit":
            let moves = values("Move:").flatMap { $0.components(separatedBy: " → ") }
            let paths = values("Path:") + values("File:") + moves
            let names = paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            return ToolCallInfo(id: id, title: (tool == "write" ? "Write " : "Edit ") + (names.isEmpty ? "a file" : names), kind: "edit",
                                rawInput: ["paths": .array(paths.map { .string($0) }), "details": .string(details)], locations: paths)
        case "read", "search", "grep", "find", "glob", "ast_grep", "ls":
            // Asked only about folders that hold keys (see `OutboundAction.secretFolders`).
            let paths = values("Path:") + values("File:") + values("Paths:")
            return ToolCallInfo(id: id, title: "\(tool): \(details)", kind: "read", rawInput: ["details": .string(details)],
                                locations: paths.isEmpty ? [details] : paths)
        case _ where tool.hasPrefix("mcp__"):
            var input: [String: JSONValue] = [:]
            if let start = details.range(of: "Arguments:\n"),
               let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(details[start.upperBound...].utf8)) { input = parsed.object ?? [:] }
            let shown = input.isEmpty ? "" : " " + input.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.string ?? $0.value.serialized())" }.joined(separator: ", ")
            input["command"] = .string(tool)
            return ToolCallInfo(id: id, title: tool + shown, kind: "execute", rawInput: .object(input))
        default:
            return ToolCallInfo(id: id, title: details.isEmpty ? tool : "\(tool): \(details)", kind: "other",
                                rawInput: ["tool": .string(tool), "details": .string(details)])
        }
    }

    /// Puts back the part of a long program that the question left out, so the rules judge all of it.
    static func completing(_ call: ToolCallInfo, from programs: some Collection<String>) -> ToolCallInfo {
        guard let details = call.rawInput?["code"]?.string, let mark = details.range(of: #"\[…\d+ch elided…\]$"#, options: .regularExpression),
              let start = details.range(of: "Code:\n") else { return call }
        let beginning = details[start.upperBound..<mark.lowerBound]
        let candidates = Set(programs.filter { $0.hasPrefix(beginning) })
        guard !candidates.isEmpty else { return call }
        var whole = call
        // Two programs may share their beginning. Judging them together can only make the answer stricter.
        whole.rawInput = ["code": .string(candidates.joined(separator: "\n"))]
        return whole
    }

    /// What the assistant asks in its own words through `confirm_with_user`.
    static func confirmationText(_ call: ToolCallInfo) -> String? {
        CriticalAction.isConfirmation(call) ? call.rawInput?["action"]?.string : nil
    }

    static func reply(_ option: PermissionOption?) -> JSONValue {
        guard let option else { return declined }
        return ["action": "accept", "content": ["value": .string(option.id)]]
    }
}
