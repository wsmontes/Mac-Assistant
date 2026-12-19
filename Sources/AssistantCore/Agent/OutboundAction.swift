import Foundation

/// Finds what leaves this Mac, what reads secrets, what a script would do and what a command would overwrite. Used by `CriticalAction`.
enum OutboundAction {
    private static func expression(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    private static let start = #"(?:^|[\s;&|(`"'/])"#

    // MARK: Sending

    /// Case matters here: `curl -F` uploads and `curl -f` does not.
    private static let sends: [NSRegularExpression] = [
        expression(start + #"git\s+(-C\s+\S+\s+)?push\b(?![^;&|\n]*--dry-run)"#),
        expression(start + #"(scp|sftp|ssh)\s"#),
        expression(start + #"rsync\s[^;&|\n]*\s\S*[\w.-]+:(?!//)"#),
        expression(start + #"gh\s+(pr|issue|gist|release|repo|label|discussion)\s+(create|comment|close|reopen|edit|review|ready|upload|fork|rename|lock|transfer)\b"#),
        expression(start + #"gh\s+workflow\s+run\b|"# + start + #"gh\s+api\b[^;&|\n]*\s(-X\s*(POST|PUT|PATCH|DELETE)|--method[ =](POST|PUT|PATCH|DELETE)|-f\s|-F\s|--field|--raw-field|--input)"#),
        expression(start + #"glab\s+(mr|issue|release)\s+(create|note|close|merge|update)\b"#),
        expression(start + #"(docker\s+push|gem\s+push|twine\s+upload|vercel|netlify\s+deploy|firebase\s+deploy|fly(ctl)?\s+deploy|wrangler\s+(deploy|publish)|aws\s+s3\s+(cp|mv|sync|rm))\b"#),
    ]
    /// Requests that carry data. Sending to a server on this Mac is ordinary work.
    private static let uploads: [NSRegularExpression] = [
        expression(start + #"curl\b[^;&|\n]*\s(-[a-zA-Z]*[dFT][\s@'"=]|--(data|form|upload-file|json|data-raw|data-binary|data-urlencode)\b|-X\s*(POST|PUT|PATCH)|--request[ =](POST|PUT|PATCH))"#),
        expression(start + #"wget\b[^;&|\n]*--(post-data|post-file|method=(POST|PUT|PATCH|DELETE))"#),
        expression(#"\b(requests|httpx|axios|session)\.(post|put|patch|delete)\s*\("#),
        expression(#"\bmethod\s*[:=]\s*["'`](POST|PUT|PATCH|DELETE)["'`]"#),
    ]
    private static let localAddress = expression(#"(https?://)?(localhost|127\.0\.0\.1|\[::1\])(:\d+)?(/|\b)"#)
    private static let address = expression(#"https?://(?!localhost\b|127\.0\.0\.1\b|\[::1\])"#)
    private static let shortcut = expression(start + #"shortcuts\s+run\s"#)

    static func reason(_ text: String) -> String? {
        if sends.contains(where: { matches($0, text) }) { return String(localized: "This sends or publishes something outside this Mac.") }
        if uploads.contains(where: { matches($0, text) }), !matches(localAddress, text) || matches(address, text) {
            return String(localized: "This sends data to another computer.")
        }
        if matches(shortcut, text) { return String(localized: "This runs a Shortcut, and what it does cannot be seen from here.") }
        return nil
    }

    // MARK: Secrets

    /// Folders where keys and logins live. The engine is told to ask about them too, since it reads files without asking otherwise.
    static let secretFolders = ["~/.ssh", "~/.gnupg", "~/.aws", "~/.kube", "~/.docker", "~/.config/gh", "~/.config/gcloud", "~/Library/Keychains",
                                "~/.omp/agent", "~/Library/Application Support/MacAssistant"]
    private static let secret = expression(
        #"(/|^|[\s'"=@])\.(ssh|gnupg|aws|kube)(/|$|[\s'"])|\.docker/config\.json|\.config/(gh/hosts|gcloud/)|Library/Keychains|\.netrc\b|\.pypirc\b|\.git-credentials\b|\bbridge\.json\b|\bid_(rsa|ed25519|ecdsa)\b|\.omp/agent/[^\s'"]*(\.key|credentials|agent\.db|auth)|\.(pem|p12|p8|pfx)($|[\s'"])|/Login Data\b|Cookies\.binarycookies"#)

    static func touchesSecrets(_ text: String) -> Bool { matches(secret, text) }

    // MARK: Scripts

    private static let script = expression(start + #"(?:(?:ba|z|da)?sh|python3?|node|ruby|perl|osascript|source|swift)\s+(?:-[a-zA-Z]+\s+)*["']?([^\s"';&|<>()-][^\s"';&|<>()]*)|(?:^|[;&|]\s*)((?:\./|/|~/)[^\s"';&|<>()]+)"#)

    /// The text of the scripts a command runs, so a deletion cannot hide inside a file. Empty when there is none or it cannot be read.
    static func scripts(in command: String, directory: URL?) -> [String] {
        var folders = [directory].compactMap { $0 }
        if let cd = command.range(of: #"(?<=\bcd )\s*[^\s;&|]+"#, options: .regularExpression) {
            folders.insert(resolve(String(command[cd]).trimmingCharacters(in: CharacterSet(charactersIn: " \"'")), in: directory), at: 0)
        }
        if folders.isEmpty { folders = [URL(fileURLWithPath: "/")] }
        return script.matches(in: command, range: NSRange(command.startIndex..., in: command)).compactMap { match -> String? in
            guard let range = Range(match.range(at: 1), in: command) ?? Range(match.range(at: 2), in: command) else { return nil }
            for folder in folders {
                let file = resolve(String(command[range]), in: folder)
                guard let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int, size < 400_000,
                      let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) else { continue }
                return text
            }
            return nil
        }
    }

    // MARK: Overwriting

    private static let redirect = expression(#"(?<![>0-9&])(?:1|&)?>\s*["']?([^\s"';&|<>()]+)"#)
    private static let copy = expression(start + #"(?:cp|mv|install|ditto|tee)\s+([^;&|<>\n]+)"#)

    /// A file that already exists, outside the assistant's own folder, that the command would replace.
    static func overwrites(_ command: String, directory: URL?) -> String? {
        let whole = NSRange(command.startIndex..., in: command)
        var targets = redirect.matches(in: command, range: whole).compactMap { Range($0.range(at: 1), in: command).map { String(command[$0]) } }
        for match in copy.matches(in: command, range: whole) {
            guard let range = Range(match.range(at: 1), in: command) else { continue }
            let words = command[range].split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
            if words.contains(where: { $0 == "-n" || $0 == "--no-clobber" || $0 == "-a" }) && !words.contains(where: { $0.hasPrefix("-") && $0.contains("f") }) { continue }
            let files = words.filter { !$0.hasPrefix("-") }
            guard let last = files.last else { continue }
            var isFolder: ObjCBool = false
            let target = resolve(last, in: directory)
            if files.count > 1, FileManager.default.fileExists(atPath: target.path, isDirectory: &isFolder), isFolder.boolValue {
                targets += files.dropLast().map { target.appendingPathComponent(($0 as NSString).lastPathComponent).path }
            } else {
                targets.append(last)
            }
        }
        for target in targets where !ApprovalPolicy.harmlessDevices.contains(target) && !target.contains("$") {
            let file = resolve(target, in: directory)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
            if let directory, ApprovalPolicy.isInside(file.resolvingSymlinksInPath().path, directory.standardizedFileURL.resolvingSymlinksInPath()) { continue }
            return file.path
        }
        return nil
    }

    private static func resolve(_ path: String, in directory: URL?) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded).standardizedFileURL
            : (directory ?? URL(fileURLWithPath: "/")).appendingPathComponent(expanded).standardizedFileURL
    }
}

/// Whether the user approved an extension's current code. The app answers, because it keeps the approvals; without it nothing is approved.
public enum ExtensionTrust {
    private static let made = try! NSRegularExpression(pattern: "mac_assistant__?(my_[a-z0-9_]+)")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var check: @Sendable (String) -> Bool = { _ in false }
    nonisolated(unsafe) private static var record: @Sendable (String) -> Void = { _ in }

    /// `check` is asked before an extension's tool runs, and `record` is called when the user allows one.
    public static func connect(check: @escaping @Sendable (String) -> Bool, record: @escaping @Sendable (String) -> Void) {
        lock.withLock { self.check = check; self.record = record }
    }
    static func isApproved(_ id: String) -> Bool { lock.withLock { check }(id) }
    static func approve(_ id: String) { lock.withLock { record }(id) }

    /// The extension whose code this call runs, or nil when it runs none. An empty name means it could not be read.
    static func extensionRun(by call: ToolCallInfo) -> String? {
        let text = [ApprovalPolicy.command(of: call), call.rawInput?["code"]?.string, call.title].compactMap { $0 }.joined(separator: " ")
        let general = text.contains("extension_run_tool") || text.contains("automation_run")
        // A tool the assistant made has a name that says which extension it is. It counts as that extension's code.
        let made = Self.made.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
        if !made.isEmpty {
            // Several in one command: approving one must not let the others through.
            guard Set(made).count == 1, !general else { return "" }
            return ToolWorkshop.extensionID(callName: made[0]) ?? ""
        }
        guard general else { return nil }
        return call.rawInput?["id"]?.string ?? ""
    }
}
