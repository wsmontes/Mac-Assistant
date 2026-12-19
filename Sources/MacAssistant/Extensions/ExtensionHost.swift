import AppKit
import AssistantCore
import Observation

private final class AskedFingerprints: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func set(_ id: String, _ value: String) { lock.withLock { values[id] = value } }
    func get(_ id: String) -> String? { lock.withLock { values[id] } }
}

/// Keeps the list of extensions current, opens their windows, asks for approval and records every change.
@MainActor @Observable
final class ExtensionHost {
    private(set) var extensions: [ExtensionInfo] = []
    let store: ExtensionStore

    @ObservationIgnored private var open: [String: ExtensionWindowController] = [:]
    @ObservationIgnored private var signatures: [String: String] = [:]
    @ObservationIgnored private var dirty: Set<String> = []
    @ObservationIgnored private var polling: Task<Void, Never>?

    init(store: ExtensionStore = ExtensionStore()) { self.store = store }

    func start() {
        guard polling == nil else { return }
        try? store.bootstrap()
        // A tool of an extension is code too: the assistant may run it only if the user approved this exact version.
        let store = store, asked = AskedFingerprints()
        ExtensionTrust.connect(check: { id in
            guard let info = try? store.info(id: id), let manifest = info.manifest else { return false }
            let fingerprint = ExtensionApproval.fingerprint(permissions: manifest.allPermissions, directory: info.directory)
            asked.set(id, fingerprint)
            return (UserDefaults.standard.dictionary(forKey: Self.approvalsKey) as? [String: String])?[id] == fingerprint
        }, record: { id in
            // What is approved is the version the question was about, not whatever is there when the answer comes.
            guard let fingerprint = asked.get(id) else { return }
            var approvals = UserDefaults.standard.dictionary(forKey: Self.approvalsKey) as? [String: String] ?? [:]
            approvals[id] = fingerprint
            UserDefaults.standard.set(approvals, forKey: Self.approvalsKey)
        })
        Task { await tick() }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await self?.tick()
            }
        }
    }

    // MARK: Watching

    /// Looks for edits. A window reloads as soon as its files change, and a change is saved to history
    /// once it has been quiet for one more tick, so a burst of edits becomes one version.
    private func tick() async {
        let root = store.root
        let latest = await Task.detached { Self.signatures(in: root) }.value
        let changed = Set(latest.keys).union(signatures.keys).filter { latest[$0] != signatures[$0] }

        if changed.isEmpty {
            if !dirty.isEmpty {
                let names = dirty.sorted().joined(separator: ", ")
                dirty = []
                let store = store
                await Task.detached { try? store.commit("Update \(names)") }.value
            }
            return
        }
        signatures = latest
        dirty.formUnion(changed)
        let store = store
        extensions = await Task.detached { store.list() }.value
        for id in changed {
            let info = extensions.first(where: { $0.id == id })
            for (key, controller) in open where controller.extensionID == id {
                if let info, info.isValid, let manifest = info.manifest, isApproved(manifest, directory: info.directory) {
                    controller.reload()
                } else {
                    // Code or permissions changed while open: close and require approval again before running it.
                    controller.window.close()
                    open[key] = nil
                }
            }
        }
    }

    nonisolated private static func signatures(in root: URL) -> [String: String] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [:] }
        var result: [String: String] = [:]
        for dir in dirs where (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && !dir.lastPathComponent.hasPrefix("_") {
            var parts: [String] = []
            if let walker = fm.enumerator(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
                for case let file as URL in walker {
                    if file.pathComponents.contains("node_modules") { walker.skipDescendants(); continue }
                    let v = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    parts.append("\(file.path.dropFirst(dir.path.count)):\(v?.contentModificationDate?.timeIntervalSince1970 ?? 0):\(v?.fileSize ?? 0)")
                }
            }
            result[dir.lastPathComponent] = parts.sorted().joined(separator: "|")
        }
        return result
    }

    // MARK: Windows

    @discardableResult
    func openWindow(extensionID: String, windowID: String? = nil) -> String? {
        let info: ExtensionInfo
        do { info = try store.info(id: extensionID) } catch { return error.localizedDescription }
        guard info.isValid, let manifest = info.manifest else { return "\(info.displayName) has problems: \(info.problems.joined(separator: " "))" }
        guard let spec = manifest.windows?.first(where: { $0.id == windowID }) ?? (windowID == nil ? manifest.windows?.first : nil) else {
            return String(localized: "\(info.displayName) has no window to open.")
        }
        guard approve(manifest, directory: info.directory) else { return String(localized: "Permissions were not approved.") }

        let key = "\(extensionID)/\(spec.id)"
        if let existing = open[key] {
            existing.reload()
            existing.show()
            return nil
        }
        let controller = ExtensionWindowController(host: self, info: info, spec: spec)
        controller.onClose = { [weak self] closed in self?.open.removeValue(forKey: "\(closed.extensionID)/\(closed.windowID)") }
        open[key] = controller
        controller.show()
        return nil
    }

    // MARK: Approval

    private nonisolated static let approvalsKey = "extensionApprovals"

    private func storedApprovals() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: Self.approvalsKey) as? [String: String] ?? [:]
    }

    private func isApproved(_ manifest: ExtensionManifest, directory: URL) -> Bool {
        let permissions = manifest.allPermissions
        guard !permissions.isEmpty else { return true }
        return storedApprovals()[manifest.id] == ExtensionApproval.fingerprint(permissions: permissions, directory: directory)
    }

    /// Windows that ask for nothing open freely. Anything else needs the user's yes, again whenever the
    /// permissions or the extension's code changes.
    private func approve(_ manifest: ExtensionManifest, directory: URL) -> Bool {
        let permissions = manifest.allPermissions
        guard !permissions.isEmpty else { return true }
        var approvals = storedApprovals()
        let fingerprint = ExtensionApproval.fingerprint(permissions: permissions, directory: directory)
        if approvals[manifest.id] == fingerprint { return true }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "Allow “\(manifest.name)” to use these?")
        alert.informativeText = permissions.summary.map { "• \($0)" }.joined(separator: "\n")
            + String(localized: "\n\nThe extension's code and permissions are shown by this approval. Any change to its files asks again. Only allow what it should be doing.")
        alert.addButton(withTitle: String(localized: "Allow"))
        alert.addButton(withTitle: String(localized: "Don’t Allow"))
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        approvals[manifest.id] = fingerprint
        UserDefaults.standard.set(approvals, forKey: Self.approvalsKey)
        return true
    }

    // MARK: Actions

    func revealInFinder(_ info: ExtensionInfo) { NSWorkspace.shared.activateFileViewerSelecting([info.directory]) }

    func remove(_ info: ExtensionInfo) {
        for (key, controller) in open where controller.extensionID == info.id { controller.window.close(); open[key] = nil }
        try? FileManager.default.trashItem(at: info.directory, resultingItemURL: nil)
        Task { await tick() }
    }

    func history(_ info: ExtensionInfo) -> [(hash: String, date: String, message: String)] {
        (try? store.history(id: info.id, limit: 15)) ?? []
    }

    func revert(_ info: ExtensionInfo, to hash: String) {
        try? store.revert(id: info.id, to: hash)
        Task { await tick() }
    }
}
