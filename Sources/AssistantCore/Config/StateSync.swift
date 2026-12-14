import Foundation

/// Keeps the assistant's settings, memory, routines and extensions in a private GitHub repository, using the
/// `git` and `gh` already on the Mac. API keys are never included: they stay in the Keychain.
public struct StateSync: Sendable {
    public struct Report: Sendable {
        public var changed: [String]
        public var message: String
    }

    public let support: URL
    public let copy: URL

    public init(support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant")) {
        self.support = support
        self.copy = support.appendingPathComponent("Sync", isDirectory: true)
    }

    /// Single files shared between machines, as (path inside the app folder, path in the repository).
    static let files = [("Config.json", "config/Config.json"), ("Memory.json", "memory/Memory.json"), ("Routines.json", "routines/Routines.json")]

    // MARK: Setup

    /// Clones `remote` (an `owner/name` or URL) into the sync folder, creating a private repository with `gh` when it does not exist.
    public func setup(remote: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: copy.appendingPathComponent(".git").path) { return }
        let url = remote.contains("://") || remote.hasPrefix("git@") ? remote : "https://github.com/\(remote).git"
        if remote.contains("://") == false, remote.hasPrefix("git@") == false {
            if (try? Self.run("gh", ["repo", "view", remote], in: support)) == nil {
                try fm.createDirectory(at: support, withIntermediateDirectories: true)
                _ = try Self.run("gh", ["repo", "create", remote, "--private", "--description", "Mac Assistant settings, memory and extensions"], in: support)
            }
        }
        try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try Self.run("git", ["clone", url, copy.path], in: support)
        try Self.ensureIdentity(in: copy)
    }

    // MARK: Sync

    /// Saves local state, merges with GitHub and applies what came from other machines.
    public func sync() throws -> Report {
        guard FileManager.default.fileExists(atPath: copy.appendingPathComponent(".git").path) else { throw SyncError("Sync is not set up. Set sync.remote and run setup first.") }
        try Self.ensureIdentity(in: copy)
        // A fresh clone of an empty-looking checkout: adopt what is already on GitHub before adding local state.
        if (try? Self.run("git", ["rev-parse", "HEAD"], in: copy)) == nil {
            _ = try? Self.run("git", ["fetch", "origin"], in: copy)
            for branch in ["main", "master"] where (try? Self.run("git", ["rev-parse", "origin/\(branch)"], in: copy)) != nil {
                _ = try Self.run("git", ["checkout", "-B", branch, "origin/\(branch)"], in: copy)
                break
            }
        }
        try export()
        var changed: [String] = []
        if try !Self.run("git", ["status", "--porcelain"], in: copy).isEmpty {
            _ = try Self.run("git", ["add", "-A"], in: copy)
            _ = try Self.run("git", ["commit", "-m", "Sync from \(Host.current().localizedName ?? "Mac")"], in: copy)
        }
        let hasUpstream = (try? Self.run("git", ["rev-parse", "--abbrev-ref", "@{u}"], in: copy)) != nil
        if hasUpstream {
            do { _ = try Self.run("git", ["pull", "--rebase", "--autostash"], in: copy) }
            catch {
                _ = try? Self.run("git", ["rebase", "--abort"], in: copy)
                throw SyncError("The same file changed on two machines. Nothing was overwritten. Resolve it in \(copy.path). \(error.localizedDescription)")
            }
        }
        if (try? Self.run("git", ["rev-parse", "HEAD"], in: copy)) != nil {
            _ = try Self.run("git", ["push", "-u", "origin", "HEAD"], in: copy)
        }
        changed = try apply()
        return Report(changed: changed, message: changed.isEmpty ? "Up to date." : "Updated \(changed.count) item(s) from GitHub.")
    }

    public func status() -> String {
        guard FileManager.default.fileExists(atPath: copy.appendingPathComponent(".git").path) else { return "not set up" }
        let last = (try? Self.run("git", ["log", "-1", "--format=%cI %s"], in: copy)) ?? ""
        return last.isEmpty ? "set up, nothing synced yet" : "last sync: \(last.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    // MARK: Copying

    /// Local state into the working copy.
    func export() throws {
        let fm = FileManager.default
        for (local, remote) in Self.files {
            let source = support.appendingPathComponent(local), target = copy.appendingPathComponent(remote)
            if fm.fileExists(atPath: source.path) { try Self.copyFile(source, to: target) }
        }
        let extensions = support.appendingPathComponent("Extensions")
        try Self.mirror(extensions, to: copy.appendingPathComponent("extensions"))
    }

    /// The working copy into local state. Returns what changed on this Mac.
    func apply() throws -> [String] {
        var changed: [String] = []
        let fm = FileManager.default
        for (local, remote) in Self.files {
            let source = copy.appendingPathComponent(remote), target = support.appendingPathComponent(local)
            guard fm.fileExists(atPath: source.path), try Self.differs(source, target) else { continue }
            try Self.copyFile(source, to: target)
            changed.append(local)
        }
        let source = copy.appendingPathComponent("extensions")
        if fm.fileExists(atPath: source.path) {
            changed += try Self.mirror(source, to: support.appendingPathComponent("Extensions"), deleting: false)
        }
        return changed
    }

    private static func differs(_ a: URL, _ b: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: b.path) else { return true }
        return try Data(contentsOf: a) != Data(contentsOf: b)
    }

    private static func copyFile(_ source: URL, to target: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try Data(contentsOf: source)
        try data.write(to: target, options: .atomic)
    }

    /// Copies files that differ, skipping `.git` folders. With `deleting`, files missing from the source are removed from the target.
    @discardableResult
    private static func mirror(_ source: URL, to target: URL, deleting: Bool = true) throws -> [String] {
        let fm = FileManager.default
        var changed: [String] = []
        guard fm.fileExists(atPath: source.path) else { return changed }
        var seen = Set<String>()
        // enumerator(atPath:) yields paths relative to the folder, which avoids /var vs /private/var mismatches.
        let enumerator = fm.enumerator(atPath: source.path)!
        for case let relative as String in enumerator {
            if relative.split(separator: "/").contains(".git") { enumerator.skipDescendants(); continue }
            let url = source.appendingPathComponent(relative)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            seen.insert(relative)
            let destination = target.appendingPathComponent(relative)
            if try differs(url, destination) { try copyFile(url, to: destination); changed.append("Extensions/" + relative) }
        }
        if deleting, let existing = fm.enumerator(atPath: target.path) {
            for case let relative as String in existing {
                var isDirectory: ObjCBool = false
                let url = target.appendingPathComponent(relative)
                if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue, !seen.contains(relative) { try? fm.removeItem(at: url) }
            }
        }
        return changed
    }

    private static func ensureIdentity(in directory: URL) throws {
        if (try? run("git", ["config", "user.email"], in: directory))?.isEmpty ?? true {
            _ = try run("git", ["config", "user.email", "mac-assistant@users.noreply.github.com"], in: directory)
            _ = try run("git", ["config", "user.name", "Mac Assistant"], in: directory)
        }
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String], in directory: URL) throws -> String {
        guard let executable = ExternalAgents.locate(tool) else { throw SyncError("\(tool) is not installed.") }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.fileExists(atPath: directory.path) ? directory : FileManager.default.homeDirectoryForCurrentUser
        process.environment = ProcessInfo.processInfo.environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw SyncError("\(tool) \(arguments.first ?? "") failed: \(String(text.suffix(400)))") }
        return text.trimmingCharacters(in: .newlines)
    }
}

public struct SyncError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
