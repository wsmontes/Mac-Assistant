import Foundation

/// Apple's command line tools. Without them `/usr/bin/git` and `/usr/bin/python3` are stubs that open Apple's install
/// window each time they run, so everything that needs git asks here first.
public enum DeveloperTools {
    public static var isInstalled: Bool {
        let output = try? ProcessRunner.runSync(executable: URL(fileURLWithPath: "/usr/bin/xcode-select"), arguments: ["-p"], timeout: 10)
        guard let output, output.terminationStatus == 0 else { return false }
        let path = output.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return FileManager.default.isExecutableFile(atPath: path + "/usr/bin/git")
    }

    /// Opens Apple's own installer window. The user confirms there.
    public static func requestInstall() async {
        _ = try? await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/xcode-select"), arguments: ["--install"], timeout: 30)
    }
}

/// Asks DeepSeek about a key before anything depends on it, so the user reads the real reason instead of a failed task.
public enum DeepSeekAccount {
    public enum Status: Equatable, Sendable { case ready, refused, noCredit, unreachable(String) }

    public static let defaultModel = "deepseek/deepseek-flash"

    public static func check(key: String, fetch: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }) async -> Status {
        var request = URLRequest(url: URL(string: "https://api.deepseek.com/user/balance")!, timeoutInterval: 20)
        request.setValue("Bearer \(key.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await fetch(request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200:
                let balance = try? JSONDecoder().decode(JSONValue.self, from: data)
                return balance?["is_available"]?.bool == false ? .noCredit : .ready
            case 401, 403: return .refused
            case 402: return .noCredit
            case let code: return .unreachable("DeepSeek answered with error \(code).")
            }
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }
}

/// What the assistant is told when it finishes or repairs its own setup.
public enum SetupRepair {
    public static func instructions(report: String) -> String {
        """
        Check that Mac Assistant is fully working on this Mac and fix what is not. This is what the app found just now:
        \(report)

        How to handle each item. Skip what is already fine, and change nothing else on this Mac:
        - developerTools is false: run `xcode-select --install`. It opens Apple's window, where the user clicks Install. Do not wait for it.
        - chrome is true and browserExtension is false: run `omp browser-relay install`, which lets you work in the user's own Chrome. \
        If it prints steps only the user can do, pass them on. chrome is false: nothing to do, Chrome is optional.
        - A permission that is not "allowed": only the user can grant it. Never click it yourself and never use tccutil. \
        Say what it is for and that the button is in Settings > Set Up and Repair.
        - freeDiskGB under 5: warn the user. Delete nothing.
        - An empty "model" is normal. Everything in this report works as it is unless an item above says otherwise.

        Be quick: this should take about five steps. Do not explore the disk, the app's files or its source, and do not look for problems \
        this report does not show. Only when one of these steps fails, find the cause and fix it if the fix is safe and reversible. \
        Otherwise explain it. At the end, call your tool mcp__mac_assistant_setup_check once \
        (it is a tool, not a shell command) to confirm the final state. If nothing needed fixing, skip that call too.
        Never ask for, read or print keys or passwords. Finish with a very short message in the user's language (\(Locale.preferredLanguages.first ?? "en")), \
        in plain words for someone who is not technical: what works, and only if needed, what is left for them to do.
        """
    }
}
