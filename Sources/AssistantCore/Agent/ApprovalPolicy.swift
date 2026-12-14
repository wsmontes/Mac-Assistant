import Foundation

public enum ApprovalMode: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Every action that changes something waits for the user.
    case askEach
    /// The user's rules decide. Whatever they do not cover is allowed, and doubtful cases ask.
    case guided
    /// Nothing asks. The model is told to warn before irreversible or harmful actions.
    case free

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .askEach: "Ask Each Time"
        case .guided: "Guided"
        case .free: "Free"
        }
    }
}

public struct GuidedRules: Codable, Equatable, Sendable {
    /// Plain-language instructions, given to the model verbatim.
    public var instructions: String
    /// When set, actions touching paths outside this folder are refused.
    public var workFolder: URL?
    public var neverDelete: Bool

    public init(instructions: String = "", workFolder: URL? = nil, neverDelete: Bool = true) {
        self.instructions = instructions
        self.workFolder = workFolder
        self.neverDelete = neverDelete
    }
}

public struct ToolCallInfo: Equatable, Sendable {
    public var id: String
    public var title: String
    /// ACP tool kinds: read, edit, delete, move, search, execute, think, fetch, switch_mode, other.
    public var kind: String
    public var rawInput: JSONValue?
    public var locations: [String]

    public init(id: String, title: String, kind: String, rawInput: JSONValue? = nil, locations: [String] = []) {
        self.id = id
        self.title = title
        self.kind = kind
        self.rawInput = rawInput
        self.locations = locations
    }
}

public enum PolicyDecision: Equatable, Sendable {
    case allow
    case deny(reason: String)
    case ask(reason: String?)
}

public struct ApprovalPolicy: Equatable, Sendable {
    public var mode: ApprovalMode
    public var rules: GuidedRules
    /// In "Ask Each Time", reading and searching do not interrupt the user.
    public var autoAllowReads: Bool

    public init(mode: ApprovalMode = .askEach, rules: GuidedRules = GuidedRules(), autoAllowReads: Bool = true) {
        self.mode = mode
        self.rules = rules
        self.autoAllowReads = autoAllowReads
    }

    static let readOnlyKinds: Set<String> = ["read", "search", "think", "fetch"]
    /// Places the agent may read from even when confined to a work folder: system tools and its own config.
    static let systemReadPrefixes = ["/usr/", "/bin/", "/sbin/", "/opt/homebrew/", "/System/", "/Library/", "/Applications/", "/private/etc/", "/dev/null"]

    public func decide(_ call: ToolCallInfo) -> PolicyDecision {
        let readOnly = Self.readOnlyKinds.contains(call.kind)
        switch mode {
        case .free:
            return .allow
        case .askEach:
            return readOnly && autoAllowReads ? .allow : .ask(reason: nil)
        case .guided:
            return decideGuided(call, readOnly: readOnly)
        }
    }

    public enum Risk: String, Sendable { case low, medium, high }

    /// How much an action could hurt. Decided by code, never by a model, so wording can never soften it.
    public static func risk(of call: ToolCallInfo) -> Risk {
        if call.kind == "delete" { return .high }
        if readOnlyKinds.contains(call.kind) { return .low }
        if let command = command(of: call) {
            if isDestructive(command) { return .high }
            if command.range(of: #"(^|[\s;&|(])sudo\s"#, options: .regularExpression) != nil { return .high }
            if command.range(of: #"(^|[\s;&|(])(chmod|chown)\s+-R"#, options: .regularExpression) != nil { return .high }
        }
        return .medium
    }

    /// Tools of this app that only read or notify. Routines may use these when nobody is watching.
    static let unattendedTools: Set<String> = [
        "whatsapp_inspect", "scan_folder", "transcribe_file", "extension_docs", "extension_list", "extension_validate",
        "extension_history", "memory_recall", "routine_list", "config_get", "agent_list", "agent_inspect", "notify_user", "speak", "present", "sync_status",
    ]

    /// What a scheduled routine may do while the user is away: read, search and use this app's read-only tools.
    /// Anything that changes something is refused rather than waiting for a person who is not there.
    public static func allowedUnattended(_ call: ToolCallInfo) -> Bool {
        if readOnlyKinds.contains(call.kind) { return true }
        guard call.kind == "execute", let command = command(of: call)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        guard command.rangeOfCharacter(from: CharacterSet(charactersIn: ";|&`$<>\n")) == nil else { return false }
        guard let first = command.split(whereSeparator: \.isWhitespace).first else { return false }
        let prefix = "mcp__mac_assistant_"
        return first.hasPrefix(prefix) && unattendedTools.contains(String(first.dropFirst(prefix.count)))
    }

    private func decideGuided(_ call: ToolCallInfo, readOnly: Bool) -> PolicyDecision {
        if call.title.contains("agent_ask") || (Self.command(of: call)?.contains("agent_ask") ?? false) {
            return .ask(reason: "This hands the task to another agent, which follows its own rules instead of yours.")
        }
        if rules.neverDelete {
            if call.kind == "delete" { return .deny(reason: "Rule: never delete. Move it to the Trash is also not allowed; ask the user instead.") }
            if call.kind == "execute", let command = Self.command(of: call), Self.isDestructive(command) {
                return .deny(reason: "Rule: never delete or overwrite. The command looks destructive: \(command)")
            }
        }
        if let folder = rules.workFolder?.standardizedFileURL.resolvingSymlinksInPath(), call.kind != "think", call.kind != "fetch" {
            for path in Self.paths(in: call, relativeTo: folder) {
                if Self.isInside(path, folder) { continue }
                if readOnly, Self.systemReadPrefixes.contains(where: { path.hasPrefix($0) }) { continue }
                return .deny(reason: "Rule: work only inside \(folder.path). \(path) is outside it.")
            }
        }
        if rules.neverDelete, call.kind == "edit", Self.paths(in: call, relativeTo: rules.workFolder ?? URL(fileURLWithPath: "/"))
            .contains(where: { FileManager.default.fileExists(atPath: $0) }) {
            return .ask(reason: "This changes a file that already exists, and the rules say never overwrite.")
        }
        return .allow
    }

    // MARK: Extracting what an action touches

    static func command(of call: ToolCallInfo) -> String? {
        call.rawInput?["command"]?.string ?? call.rawInput?["cmd"]?.string
    }

    private static let destructive = try! NSRegularExpression(pattern: #"(^|[\s;&|(])(rm|rmdir|unlink|shred|trash|truncate|dd|mkfs|srm)(\s|$)|find\b[^|;]*-delete|git\s+(clean|reset\s+--hard|checkout\s+--|restore\s+--source)|git\s+push\b[^|;]*(--force|-f\b)|git\s+branch\s+-D"#)

    static func isDestructive(_ command: String) -> Bool {
        destructive.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil
    }

    /// Absolute, standardised paths named by the action: its locations, path-like input fields and
    /// path-looking words inside a shell command.
    static func paths(in call: ToolCallInfo, relativeTo base: URL) -> [String] {
        var raw = call.locations
        if let input = call.rawInput {
            for key in ["path", "file_path", "filePath", "file", "cwd", "directory", "dir", "target", "destination", "source", "paths", "outputDir", "output_dir", "folder", "inputPath"] {
                if let value = input[key] { raw += value.allStrings }
            }
        }
        if let command = command(of: call) {
            raw += command.split(whereSeparator: { $0.isWhitespace || "\"'`;|&()<>".contains($0) })
                .map(String.init).filter { $0.hasPrefix("/") || $0.hasPrefix("~") || $0.hasPrefix("../") || $0 == ".." }
        }
        return raw.compactMap { item -> String? in
            guard !item.isEmpty, !item.contains("://"), !harmlessDevices.contains(item) else { return nil }
            let expanded = (item as NSString).expandingTildeInPath
            let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : URL(fileURLWithPath: expanded, relativeTo: base)
            return url.standardizedFileURL.resolvingSymlinksInPath().path
        }
    }

    /// Redirect targets such as `2>/dev/null` touch nothing real.
    static let harmlessDevices: Set<String> = ["/dev/null", "/dev/stdout", "/dev/stderr", "/dev/tty", "/dev/zero"]

    static func isInside(_ path: String, _ folder: URL) -> Bool {
        let root = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        return path == folder.path || path.hasPrefix(root)
    }
}

/// The guidance appended to the agent's system prompt for the chosen mode.
public enum AgentPrompts {
    public static func system(for policy: ApprovalPolicy, helperAvailable: Bool, memory: String = "") -> String {
        var text = """
        You are the assistant built into Mac Assistant, a personal AI companion that lives in the user's Mac menu bar. \
        You help with anything: work, projects, writing, code, files, automations, questions, planning, or simply \
        talking. Be warm, direct and brief, like a capable friend who knows the user. Answer in the language the user \
        writes or speaks. Take initiative: when something is clearly the next step, offer it or do it within the rules below. \
        You have a shell and file tools, so you can build programs, scripts and integrations, and control the Mac \
        (for example with osascript, shortcuts or open).

        Files and folders: macOS asks the user for permission whenever you open a protected folder, and one wide search \
        triggers a dozen questions. So never scan the home folder or look around (no find or glob over ~, no walking \
        Desktop, Documents, Downloads, Pictures, Music or Movies to find something). Work in the folder you were given. \
        When you do not know where a file is, use Spotlight (mdfind -name), which needs no permission, or ask the user. \
        Open a protected folder only when the user named it or clearly means it.
        """
        if helperAvailable {
            text += """

            The app's own tools are available through the MCP server "mac-assistant". Prefer them over scripts:
            - Extensions: extension_docs (read first), extension_create, extension_validate, extension_open_window, \
            extension_run_tool, automation_run, extension_history, extension_revert. Use them to give the user new windows, \
            tools and automations. The user can ask for any new feature and you build it.
            - Memory: memory_remember, memory_recall, memory_forget. Save durable facts and preferences the user tells you \
            (people, habits, projects, how they like answers) without being asked, and never save secrets.
            - Initiative: routine_create, routine_list, routine_cancel schedule things you do on your own (a morning \
            briefing, a reminder, a check on a folder). Each run costs tokens, so prefer a few meaningful routines. \
            notify_user shows a notification and speak says something aloud.
            - Beyond text: present shows a floating glass card you design in HTML, with sound, a haptic tap and \
            narration. Use it when something is better seen than read (a chart, a plan, a timer, a picture, a choice with \
            buttons, a small celebration). Keep it tasteful and quiet, in the spirit of macOS.
            - Settings and other agents: config_get and config_set read and change the app's settings (you may tune them \
            yourself, then tell the user). agent_list, agent_inspect and agent_ask hand work to Codex, Claude Code or OMP. \
            sync_now saves settings, memory, routines and extensions to the user's private GitHub repository; call it after \
            you change something the user would want on another Mac.
            - Live view: when you operate another app's window (a browser, Finder, anything), call live_view_show first \
            with the app name so the user can watch in a small floating window. Update it with live_view_caption as you go \
            and call live_view_hide when done. If you reach a login, a CAPTCHA or anything only the user can do, say so \
            and stop, so they can take over.
            - Audio: whatsapp_inspect, scan_folder, transcribe_file, transcribe_folder, whatsapp_export_timeline. They use the \
            transcription engine the user chose in Settings. Write results to new files and do not overwrite existing ones \
            unless the user asks.
            """
        }
        let notes = memory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            text += "\n\nWhat you remember about the user (use it naturally, do not recite it):\n\(notes)"
        }
        text += """


        Messages that start with "[voice]" were spoken aloud and your answer will be read aloud: reply in one to three \
        short, natural sentences with no lists or markdown. Messages that start with "[routine]" come from a schedule you \
        created: do the task, and speak up only if there is something worth the user's attention; otherwise end with the \
        single word "quiet".
        The user may have handed you this as one of several tasks that run side by side, and may speak to you again while \
        you work. A new message that arrives mid-task is a change of plan or an addition: follow it, and carry on from what \
        you already found instead of starting over or repeating finished steps.
        Messages that start with "[task]" come from the voice assistant that handed you this job while it talks with the user. \
        Do the job, and end with a short plain result of at most three sentences that can be read aloud; put anything long in a file.
        Before a long or risky job, say your plan in two to four short lines first, then do it.
        When you finish, say briefly what you produced and where it is.
        """

        switch policy.mode {
        case .askEach:
            text += "\n\nThe user approves every action that changes something. State briefly what you intend before acting."
        case .guided:
            text += "\n\nThe user set rules you must follow strictly. If a request conflicts with them, explain and stop."
            let instructions = policy.rules.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if !instructions.isEmpty { text += "\nUser instructions: \(instructions)" }
            if let folder = policy.rules.workFolder { text += "\nWork only inside this folder: \(folder.path)" }
            if policy.rules.neverDelete { text += "\nNever delete, overwrite or move files out of place." }
        case .free:
            text += """

            The user gave you full autonomy and nothing will ask for confirmation, so the care is yours. \
            Before any irreversible or potentially harmful action (deleting or overwriting files, moving data out of \
            the user's folders, force-pushing, installing software, sending data to an external service), \
            first say in one sentence what you are about to do and why. Prefer a reversible way \
            (write a new file, move to the Trash). If the request does not clearly cover the action, do not do it.
            """
        }
        return text
    }
}
