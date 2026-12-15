import Foundation
import CryptoKit
import Darwin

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
    static let files = [("Config.json", "config/Config.json"), ("Memory.sqlite", "memory/Memory.sqlite"),
                        ("Memory.json", "memory/Memory.json"), ("Routines.json", "routines/Routines.json")]

    // MARK: Setup

    /// Clones `remote` (an `owner/name` or URL) into the sync folder, creating a private repository with `gh` when it does not exist.
    public func setup(remote: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: copy.appendingPathComponent(".git").path) { return }
        let ownerName = try Self.ownerName(remote)
        let url: String
        if let ownerName {
            url = "https://github.com/\(ownerName).git"
            if (try? Self.run("gh", ["repo", "view", ownerName], in: support)) == nil {
                try fm.createDirectory(at: support, withIntermediateDirectories: true)
                _ = try Self.run("gh", ["repo", "create", ownerName, "--private", "--description", "Mac Assistant settings, memory and extensions"], in: support)
            }
        } else {
            url = try Self.validatedURL(remote)
        }
        try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !fm.fileExists(atPath: copy.path) || ((try? fm.contentsOfDirectory(atPath: copy.path).isEmpty) ?? false) else {
            throw SyncError("The sync folder already exists and is not a git checkout: \(copy.path)")
        }
        _ = try Self.run("git", ["clone", url, copy.path], in: support)
        try Self.ensureIdentity(in: copy)
    }

    /// Accepts `owner/name`, an https/ssh/file URL or a local absolute path. Rejects option-like input and control characters.
    static func ownerName(_ remote: String) throws -> String? {
        guard !remote.isEmpty, !remote.hasPrefix("-"), !remote.contains(where: { $0.isNewline || $0.isWhitespace && $0 != " " }) else {
            throw SyncError("Remote must be owner/name or a repository URL.")
        }
        if remote.contains("://") || remote.hasPrefix("git@") || remote.hasPrefix("/") { return nil }
        guard remote.range(of: "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", options: .regularExpression) != nil else {
            throw SyncError("Remote must be owner/name or a repository URL.")
        }
        return remote
    }

    static func validatedURL(_ remote: String) throws -> String {
        guard !remote.isEmpty, !remote.hasPrefix("-"), !remote.contains(where: { $0.isNewline }) else {
            throw SyncError("Remote must be owner/name or a repository URL.")
        }
        if remote.hasPrefix("git@") {
            guard remote.range(of: "^git@[A-Za-z0-9.-]+:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(\\.git)?$", options: .regularExpression) != nil else {
                throw SyncError("Invalid SSH repository address.")
            }
            return remote
        }
        if remote.hasPrefix("/") {
            guard FileManager.default.fileExists(atPath: remote) else { throw SyncError("Local repository does not exist: \(remote)") }
            return remote
        }
        guard let url = URL(string: remote), let scheme = url.scheme?.lowercased(), ["https", "ssh", "file"].contains(scheme) else {
            throw SyncError("Repository URL must be https, ssh or file.")
        }
        if scheme == "file" {
            guard FileManager.default.fileExists(atPath: url.path) else { throw SyncError("Local repository does not exist: \(remote)") }
            return remote
        }
        guard url.host?.isEmpty == false else { throw SyncError("Repository URL must include a host.") }
        return remote
    }

    // MARK: Sync

    /// Saves local state, merges with GitHub and applies what came from other machines.
    public func sync() throws -> Report {
        let lock = try FileLock(url: support.appendingPathComponent(".sync.lock"))
        return try lock.withLock { try syncLocked() }
    }

    private func syncLocked() throws -> Report {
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
        let exportedDigest = try localDigest()
        var changed: [String] = []
        let managed = ["config", "memory", "routines", "extensions"].filter { FileManager.default.fileExists(atPath: copy.appendingPathComponent($0).path) }
        let status = managed.isEmpty ? "" : try Self.run("git", ["status", "--porcelain", "--"] + managed, in: copy)
        if !status.isEmpty {
            _ = try Self.run("git", ["add", "-A", "--"] + managed, in: copy)
            _ = try Self.run("git", ["commit", "-m", "Sync from \(Host.current().localizedName ?? "Mac")"], in: copy)
        }
        let hasUpstream = (try? Self.run("git", ["rev-parse", "--abbrev-ref", "@{u}"], in: copy)) != nil
        if hasUpstream {
            do { _ = try Self.run("git", ["pull", "--rebase"], in: copy) }
            catch {
                _ = try? Self.run("git", ["rebase", "--abort"], in: copy)
                throw SyncError("The same file changed on two machines. Nothing was overwritten. Resolve it in \(copy.path). \(error.localizedDescription)")
            }
        }
        if (try? Self.run("git", ["rev-parse", "HEAD"], in: copy)) != nil {
            _ = try Self.run("git", ["push", "-u", "origin", "HEAD"], in: copy)
        }
        // Do not overwrite a file that the user or another process changed while sync was running.
        guard try localDigest() == exportedDigest else {
            throw SyncError("Local state changed while sync was running. Nothing was overwritten; run sync again.")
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
            if fm.fileExists(atPath: source.path), !Self.isSymbolicLink(source) { try Self.copySyncedFile(source, to: target) }
        }
        let extensions = support.appendingPathComponent("Extensions")
        try Self.mirror(extensions, to: copy.appendingPathComponent("extensions"), deleting: true, rejectSymlinks: false)
    }

    /// The working copy into local state. Returns what changed on this Mac.
    func apply() throws -> [String] {
        var changed: [String] = []
        let fm = FileManager.default
        for (local, remote) in Self.files {
            let source = copy.appendingPathComponent(remote), target = support.appendingPathComponent(local)
            if fm.fileExists(atPath: source.path), Self.isSymbolicLink(source) {
                throw SyncError("Refusing to apply a symlink from the sync repository: \(remote)")
            }
            guard fm.fileExists(atPath: source.path), try Self.differs(source, target) else { continue }
            try Self.copySyncedFile(source, to: target)
            changed.append(local)
        }
        let source = copy.appendingPathComponent("extensions")
        if fm.fileExists(atPath: source.path) {
            changed += try Self.mirror(source, to: support.appendingPathComponent("Extensions"), deleting: false, rejectSymlinks: true)
        }
        return changed
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    private static func differs(_ a: URL, _ b: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: b.path) else { return true }
        if isSymbolicLink(b) { return true }
        return try Data(contentsOf: a) != Data(contentsOf: b)
    }

    private static func copySyncedFile(_ source: URL, to target: URL) throws {
        if source.pathExtension.lowercased() == "sqlite" {
            try SQLiteConnection.backup(from: source, to: target)
        } else {
            try copyFile(source, to: target)
        }
    }

    private static func copyFile(_ source: URL, to target: URL) throws {
        guard !isSymbolicLink(source) else { throw SyncError("Refusing to copy a symlink: \(source.lastPathComponent)") }
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if isSymbolicLink(target) { try fm.removeItem(at: target) }
        let data = try Data(contentsOf: source)
        try data.write(to: target, options: .atomic)
    }

    /// A digest of what would be overwritten locally, used to detect concurrent edits during a sync.
    private func localDigest() throws -> String {
        var hasher = SHA256()
        let fm = FileManager.default
        for (local, _) in Self.files {
            let url = support.appendingPathComponent(local)
            hasher.update(data: Data(local.utf8))
            if fm.fileExists(atPath: url.path), !Self.isSymbolicLink(url), let data = try? Data(contentsOf: url) {
                hasher.update(data: Data(SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined().utf8))
            } else {
                hasher.update(data: Data("missing".utf8))
            }
        }
        let extensions = support.appendingPathComponent("Extensions")
        if let walker = fm.enumerator(at: extensions, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
            var entries: [String] = []
            for case let url as URL in walker {
                if url.pathComponents.contains(".git") { walker.skipDescendants(); continue }
                guard !Self.isSymbolicLink(url), (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                let relative = String(url.path.dropFirst(extensions.path.count))
                let digest = (try? Data(contentsOf: url)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? "unreadable"
                entries.append(relative + ":" + digest)
            }
            hasher.update(data: Data(entries.sorted().joined(separator: "\n").utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Copies files that differ, skipping `.git` folders and symlinks. With `deleting`, files missing from the source are removed from the target.
    @discardableResult
    private static func mirror(_ source: URL, to target: URL, deleting: Bool = true, rejectSymlinks: Bool = false) throws -> [String] {
        let fm = FileManager.default
        var changed: [String] = []
        guard fm.fileExists(atPath: source.path) else { return changed }
        let targetPath = target.standardizedFileURL.path
        var seen = Set<String>()
        // enumerator(atPath:) yields paths relative to the folder, which avoids /var vs /private/var mismatches.
        let enumerator = fm.enumerator(atPath: source.path)!
        for case let relative as String in enumerator {
            if relative.split(separator: "/").contains(".git") { enumerator.skipDescendants(); continue }
            let url = source.appendingPathComponent(relative)
            if isSymbolicLink(url) {
                if rejectSymlinks { throw SyncError("Refusing to apply a symlink from the sync repository: extensions/\(relative)") }
                enumerator.skipDescendants()
                continue
            }
            guard !relative.split(separator: "/").contains("..") else { continue }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            seen.insert(relative)
            let destination = target.appendingPathComponent(relative).standardizedFileURL
            guard destination.path.hasPrefix(targetPath + "/") else {
                throw SyncError("Refusing to copy outside the target folder: \(relative)")
            }
            if isSymbolicLink(destination) {
                if rejectSymlinks { throw SyncError("Refusing to overwrite a local symlink: Extensions/\(relative)") }
                continue
            }
            if try differs(url, destination) {
                try copyFile(url, to: destination)
                changed.append("Extensions/" + relative)
            }
        }
        if deleting, let existing = fm.enumerator(atPath: target.path) {
            for case let relative as String in existing {
                var isDirectory: ObjCBool = false
                let url = target.appendingPathComponent(relative)
                if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue, !seen.contains(relative) {
                    let standardized = url.standardizedFileURL.path
                    if standardized.hasPrefix(targetPath + "/") { try? fm.removeItem(at: url) }
                }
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
        let gitArguments = tool == "git" ? ["-c", "core.hooksPath=/dev/null"] + arguments : arguments
        var environment = ProcessInfo.processInfo.environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { _, new in new }
        environment["GIT_ASKPASS"] = "/usr/bin/true"
        let output = try ProcessRunner.runSync(
            executable: executable,
            arguments: gitArguments,
            directory: FileManager.default.fileExists(atPath: directory.path) ? directory : FileManager.default.homeDirectoryForCurrentUser,
            environment: environment,
            timeout: 180,
            maxOutputBytes: 2_000_000
        )
        if output.timedOut { throw SyncError("\(tool) \(arguments.first ?? "") timed out.") }
        let text = output.combinedText
        guard output.terminationStatus == 0 else { throw SyncError("\(tool) \(arguments.first ?? "") failed: \(String(text.suffix(400)))") }
        return text.trimmingCharacters(in: .newlines)
    }
}

public struct SyncError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

private final class FileLock {
    private var descriptor: Int32

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw SyncError("Could not open sync lock file.") }
    }

    func withLock<T>(_ body: () throws -> T) throws -> T {
        guard flock(descriptor, LOCK_EX) == 0 else { throw SyncError("Could not lock sync.") }
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
        }
        return try body()
    }

    deinit { if descriptor >= 0 { close(descriptor) } }
}
