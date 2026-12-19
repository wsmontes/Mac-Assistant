import Foundation

/// Runs a program the assistant wrote inside the system's own sandbox: no network unless declared, and writing only where it was told.
public enum Sandbox {
    static let executable = URL(fileURLWithPath: "/usr/bin/sandbox-exec")

    /// Places a made tool may never read, whatever it declares.
    private static let secrets = [".ssh", ".gnupg", ".aws", ".omp", ".config/gh", "Library/Keychains", "Library/Cookies", "Library/Messages", "Library/Mail",
                                  "Library/Application Support/Google/Chrome", "Library/Application Support/Firefox", "Library/Safari",
                                  "Library/Application Support/MacAssistant/bridge.json", "Library/Application Support/MacAssistant/History.sqlite",
                                  "Library/Application Support/MacAssistant/Memory.sqlite", "Library/Application Support/MacAssistant/Knowledge.sqlite"]

    static func profile(writable: [URL], network: Bool) -> String {
        func quote(_ path: String) -> String { "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        // The kernel sees real paths, so /tmp has to be named as /private/tmp.
        func real(_ url: URL) -> String {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            return realpath(url.path, &buffer) != nil ? String(cString: buffer) : url.path
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        var lines = ["(version 1)", "(allow default)", "(deny file-write*)",
                     "(allow file-write* (literal \"/dev/null\") (literal \"/dev/stdout\") (literal \"/dev/stderr\") (literal \"/dev/tty\") (literal \"/dev/dtracehelper\"))"]
        for url in writable { lines.append("(allow file-write* (subpath \(quote(real(url)))))") }
        for path in secrets { lines.append("(deny file-read* file-write* (subpath \(quote(real(home.appendingPathComponent(path))))))") }
        // Without these a tool could have another program act for it, outside the sandbox.
        lines.append("(deny appleevent-send)")
        lines.append("(deny process-exec (literal \"/usr/bin/open\") (literal \"/usr/bin/osascript\") (literal \"/usr/bin/security\") (literal \"/bin/launchctl\") (literal \"/usr/bin/at\") (literal \"/usr/bin/crontab\"))")
        if !network { lines.append("(deny network*)") }
        return lines.joined(separator: "\n")
    }

    static func wrap(_ program: URL, _ arguments: [String], writable: [URL], network: Bool) -> (executable: URL, arguments: [String]) {
        (executable, ["-p", profile(writable: writable, network: network), program.path] + arguments)
    }
}
