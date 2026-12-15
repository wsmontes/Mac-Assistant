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
            self = .approval(ToolCallInfo(id: UUID().uuidString, title: details.isEmpty ? tool : "\(tool): \(details)",
                                          kind: "execute", rawInput: ["code": .string(details)]), options)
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

    static func reply(_ option: PermissionOption?) -> JSONValue {
        guard let option else { return declined }
        return ["action": "accept", "content": ["value": .string(option.id)]]
    }
}
