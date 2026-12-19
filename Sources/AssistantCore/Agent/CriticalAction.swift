import Foundation

/// Recognises the few actions worth stopping for when the user let the assistant work on its own: the ones that destroy
/// something, change the system or its security, or reach other people. Decided by code, so wording can never soften it.
///
/// It reads what an action says it will do. What a click on screen leads to cannot always be read from the code, so the assistant
/// is also told to call `confirm_with_user` before such a click.
enum CriticalAction {
    static let confirmTool = "confirm_with_user"
    /// OMP shows at most the first 2,000 characters of a program when it asks, followed by this mark.
    static let cutMark = "ch elided"

    private struct Rule {
        let expression: NSRegularExpression
        let reason: String
        init(_ pattern: String, _ reason: String) {
            expression = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            self.reason = reason
        }
        func matches(_ text: String) -> Bool { expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
    }

    private static let deletes = String(localized: "This deletes or overwrites something for good.")
    private static let system = String(localized: "This changes the system or its security.")
    private static let reaches = String(localized: "This sends, publishes or removes something outside this Mac.")
    private static let secrets = String(localized: "This reads or changes passwords and keys.")
    private static let start = #"(?:^|[\s;&|(`"'/])"#

    /// Commands and programs alike: a program can run a command, and a command can run a program.
    private static let rules: [Rule] = [
        Rule(#"\b(shutil\.rmtree|os\.(remove|unlink|rmdir|removedirs)|rmSync|rmdirSync|unlinkSync|removeItem|trashItem)\b"#, deletes),
        Rule(#"\b(fs|fsp|promises|Deno|Bun)\.(rm|rmdir|unlink|remove)\s*\(|\.unlink\s*\("#, deletes),
        Rule(#"\b(drop\s+(table|database|schema|collection)|truncate\s+table|delete\s+from)\b"#, deletes),
        Rule(#"\brsync\b.*--delete|\bgit\s+stash\s+(drop|clear)\b|\bempty\s+(the\s+)?trash\b"#, deletes),
        Rule(start + #"(brew\s+(uninstall|remove|rm|autoremove)|docker\s+(rm|rmi|volume\s+rm|system\s+prune)|kubectl\s+delete|terraform\s+(destroy|apply))\b"#, deletes),
        Rule(start + #"sudo\s|with\s+administrator\s+privileges"#, system),
        Rule(start + #"(chmod|chown)\s+-\w*R"#, system),
        Rule(start + #"(shutdown|reboot|halt|csrutil|nvram|spctl|tccutil|systemsetup|killall|pkill)\b"#, system),
        Rule(start + #"diskutil\s+(erase|partition|reformat|apfs\s+delete|zero)"#, system),
        Rule(start + #"launchctl\s+(bootout|unload|disable|remove)\b|\bdefaults\s+delete\b"#, system),
        Rule(start + #"security\s+(delete|find|dump|export|set|add|import|unlock)"#, secrets),
        Rule(#">\s*\S*(\.zshrc|\.zprofile|\.zshenv|\.bash_profile|\.bashrc|/LaunchAgents/|/LaunchDaemons/|^/etc/)"#, system),
        Rule(#"\b(curl|wget)\b[^;\n]*\|\s*(sudo\s+)?(ba|z|da)?sh\b"#, String(localized: "This runs a program straight from the internet.")),
        Rule(#"\bagentMode\b"#, String(localized: "This changes what the assistant may do without asking.")),
        Rule(start + #"(npm|yarn|pnpm|cargo)\s+publish\b|\bgh\s+(repo\s+(delete|edit|archive)|release\s+(create|delete)|pr\s+merge)\b"#, reaches),
        Rule(start + #"(sendmail|mail)\s+-|\bcurl\b.*(-X\s*|--request[ =])DELETE\b"#, reaches),
        Rule(#"\b(send\s+(theMessage|newMessage|msg|message|"[^"]*"\s+to)|tell\s+application\s+"Finder"\s+to\s+delete)"#, reaches),
    ]

    /// A click or key press on something named like an irreversible button, in English, Portuguese or Spanish.
    private static let presses = Rule(#"\b(click|dblclick|press|tap|AXPress|submit)\b"#, "")
    private static let button = Rule(
        #"["'`/=(:>]\s*(delete|remove|erase|discard|empty trash|send|submit|publish|post|share|pay|buy|purchase|place order|check ?out|subscribe|transfer|confirm|apagar|excluir|deletar|remover|descartar|enviar|publicar|postar|compartilhar|pagar|comprar|finalizar|assinar|transferir|confirmar|borrar|eliminar)\b"#,
        String(localized: "This presses a button that may delete, send, publish or pay."))

    /// Files that decide how the Mac starts, or who may get in.
    private static let sensitivePaths = ["/.ssh/", "/.gnupg/", "/.aws/", "/LaunchAgents/", "/LaunchDaemons/", "/etc/", "/.zshrc", "/.zprofile", "/.zshenv",
                                         "/.bash_profile", "/.bashrc", "/.profile", "/System/", "/.omp/agent/"]
    private static let words = try! NSRegularExpression(pattern: #"^(delete|remove|uninstall|send|publish|post|pay|buy|purchase|transfer|submit|erase|wipe|drop)$"#)

    static func isConfirmation(_ call: ToolCallInfo) -> Bool {
        call.title.contains(confirmTool) || (ApprovalPolicy.command(of: call)?.contains(confirmTool) ?? false)
    }

    /// Why the action is critical, or nil when it is an ordinary step.
    static func reason(_ call: ToolCallInfo) -> String? {
        if isConfirmation(call) { return String(localized: "The assistant wants your word before this step.") }
        if call.kind == "delete" { return deletes }
        if readsSecrets(call) { return secrets }
        if ApprovalPolicy.readOnlyKinds.contains(call.kind) { return nil }

        if let id = ExtensionTrust.extensionRun(by: call), id.isEmpty || !ExtensionTrust.isApproved(id) {
            return id.isEmpty ? String(localized: "This runs code from an extension, and which one could not be read.")
                : String(localized: "This runs code from the extension “\(id)” that you have not approved. Allowing it approves this version.")
        }

        let command = ApprovalPolicy.command(of: call)
        let tool = [call.title, command ?? ""].compactMap(toolName).first
        if let tool {
            if tool.hasSuffix("agent_ask") { return String(localized: "This hands the task to another agent, which follows its own rules.") }
            if tool.hasSuffix("self_update") { return String(localized: "This replaces Mac Assistant with a version it built itself, and then restarts it.") }
            // Tools of other services the user connected to OMP, such as mail. The app's own tools are reversible, except the ones above.
            if !tool.hasPrefix("mcp__mac_assistant_"), tool.split(whereSeparator: { "_-.".contains($0) }).contains(where: { word in
                let word = word.lowercased()
                return words.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)) != nil
            }) { return reaches }
        }
        // OMP asks about these only when they change something there, such as opening or merging a pull request.
        if let tool = call.rawInput?["tool"]?.string, ["github", "gitlab"].contains(tool) { return reaches }
        if let tool = call.rawInput?["tool"]?.string, ["task", "vibe_spawn", "vibe_send"].contains(tool) {
            return String(localized: "This hands work to a helper that does not follow your rules.")
        }
        let code = call.rawInput?["code"]?.string
        for text in [command, code].compactMap({ $0 }) {
            if ApprovalPolicy.isDestructive(text) { return deletes }
            if let rule = rules.first(where: { $0.matches(text) }) { return rule.reason }
            if OutboundAction.touchesSecrets(text) { return secrets }
            if let reason = OutboundAction.reason(text) { return reason }
        }
        if let command {
            for script in OutboundAction.scripts(in: command, directory: call.directory) {
                if let reason = judge(script) { return String(localized: "It runs a script.") + " " + reason }
            }
            if let file = OutboundAction.overwrites(command, directory: call.directory) { return String(localized: "This replaces a file that already exists: \(file)") }
        }
        if let code {
            if code.contains(cutMark) { return String(localized: "This program is too long to check, so it needs your eyes.") }
            if presses.matches(code), button.matches(code) { return button.reason }
        }
        if call.kind == "edit" || call.kind == "move" {
            let paths = ApprovalPolicy.paths(in: call, relativeTo: URL(fileURLWithPath: "/"))
            if paths.contains(where: { path in sensitivePaths.contains { path.contains($0) } }) { return system }
        }
        return nil
    }

    /// The same rules applied to a script's text.
    private static func judge(_ text: String) -> String? {
        if ApprovalPolicy.isDestructive(text) { return deletes }
        if let rule = rules.first(where: { $0.matches(text) }) { return rule.reason }
        if OutboundAction.touchesSecrets(text) { return secrets }
        return OutboundAction.reason(text)
    }

    /// True when an action names a file that holds keys or logins, even if it only reads it.
    static func readsSecrets(_ call: ToolCallInfo) -> Bool {
        ApprovalPolicy.paths(in: call, relativeTo: call.directory ?? URL(fileURLWithPath: "/")).contains(where: OutboundAction.touchesSecrets)
            || call.locations.contains(where: OutboundAction.touchesSecrets)
    }

    private static func toolName(in text: String) -> String? {
        guard let range = text.range(of: #"mcp__[A-Za-z0-9_.\-]+"#, options: .regularExpression) else { return nil }
        return String(text[range])
    }
}
