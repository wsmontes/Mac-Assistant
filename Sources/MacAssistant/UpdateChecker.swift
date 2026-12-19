import AssistantCore
import Foundation
import Observation

/// Tells the user when a newer version was released. It never downloads or installs anything.
@MainActor @Observable
final class UpdateChecker {
    static let shared = UpdateChecker()
    private(set) var available: Release?
    private(set) var checking = false
    private(set) var problem: String?
    private var timer: Timer?

    static var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    /// A copy built from source updates itself with scripts/self-update.py.
    static var isSourceBuild: Bool { Bundle.main.bundleIdentifier == nil || Bundle.main.url(forResource: "source-repo", withExtension: "txt") != nil }

    private static let lastCheckKey = "lastUpdateCheck"
    private static let announcedKey = "announcedUpdate"

    func start() {
        guard !Self.isSourceBuild else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in Task { @MainActor in await self?.checkIfDue() } }
        Task { await checkIfDue() }
    }

    private func checkIfDue() async {
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        // A day after the last check, or at launch to show again what was found before.
        guard AppModel.companion.config.bool("updates.check"), Date().timeIntervalSince(last) > 86_400 || available == nil && UserDefaults.standard.string(forKey: Self.announcedKey) != nil else { return }
        await check()
    }

    func check() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        do {
            var request = URLRequest(url: Release.latest, timeoutInterval: 20)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let release = Release(json: data) else { throw URLError(.badServerResponse) }
            problem = nil
            UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
            available = release.isNewer(than: Self.currentVersion) ? release : nil
            guard let available else { UserDefaults.standard.removeObject(forKey: Self.announcedKey); return }
            if UserDefaults.standard.string(forKey: Self.announcedKey) != available.version {
                UserDefaults.standard.set(available.version, forKey: Self.announcedKey)
                Notifier.post(id: UUID(), heading: String(localized: "Mac Assistant \(available.version) is out"),
                              body: String(localized: "Download it from Settings › General."))
            }
        } catch {
            problem = String(localized: "Could not check for a new version.")
            Log.error(.updates, error.localizedDescription)
        }
    }
}
