import AVFoundation
import AppKit
import Observation
import Security
import Speech
import UserNotifications

/// The permissions macOS asks the user for, with their state and a way to ask in context.
@MainActor @Observable
final class Permissions {
    enum State { case allowed, notAsked, denied }

    private(set) var notifications: State = .notAsked
    private(set) var microphone: State = .notAsked
    private(set) var speech: State = .notAsked
    private(set) var screen: State = .notAsked
    private(set) var folders: State = .notAsked
    /// Clicking and typing in other apps.
    private(set) var accessibility: State = .notAsked

    private let defaults = UserDefaults.standard
    private static let askedScreen = "askedScreenRecording"
    private static let askedFolders = "askedFolders"
    private static let askedAccessibility = "askedAccessibility"
    private static let folderAccess = "folderAccess"
    private static let identityKey = "signingIdentity"

    static let folderURLs: [URL] = ["Documents", "Desktop", "Downloads"].map {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent($0)
    }

    static func settingsURL(_ pane: String) -> URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)")!
    }

    var recommendedDone: Bool { notifications == .allowed }

    // MARK: Reading state (never shows a prompt)

    /// Who macOS believes this app is. When it changes, macOS asks again for everything, so what we remember about asking is stale.
    /// A real certificate keeps it steady across rebuilds. An ad-hoc signature changes with every build.
    static var signingIdentity: String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let details = info as? [String: Any] else { return "unknown" }
        if let certificates = details[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certificates.first,
           let name = SecCertificateCopySubjectSummary(leaf) as String? { return "certificate:\(name)" }
        if let unique = details[kSecCodeInfoUnique as String] as? Data { return "adhoc:" + unique.map { String(format: "%02x", $0) }.joined() }
        return "unsigned"
    }

    private func forgetAnswersIfIdentityChanged() {
        let identity = Self.signingIdentity
        guard defaults.string(forKey: Self.identityKey) != identity else { return }
        defaults.set(identity, forKey: Self.identityKey)
        for key in [Self.askedFolders, Self.askedScreen, Self.askedAccessibility, Self.folderAccess] { defaults.removeObject(forKey: key) }
    }

    func refresh() async {
        forgetAnswersIfIdentityChanged()
        switch await Notifier.authorization() {
        case .authorized, .provisional, .ephemeral: notifications = .allowed
        case .denied: notifications = .denied
        default: notifications = .notAsked
        }
        microphone = Self.map(AVCaptureDevice.authorizationStatus(for: .audio))
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: speech = .allowed
        case .denied, .restricted: speech = .denied
        default: speech = .notAsked
        }
        if CGPreflightScreenCaptureAccess() { screen = .allowed } else { screen = defaults.bool(forKey: Self.askedScreen) ? .denied : .notAsked }
        accessibility = AXIsProcessTrusted() ? .allowed : (defaults.bool(forKey: Self.askedAccessibility) ? .denied : .notAsked)
        // Listing a protected folder is what makes macOS ask, so state is never probed that way. It is the result of the
        // one time we asked, on purpose, in requestFolders().
        if defaults.bool(forKey: Self.askedFolders) {
            folders = defaults.string(forKey: Self.folderAccess) == "allowed" ? .allowed : .denied
        } else {
            folders = .notAsked
        }
    }

    private static func map(_ status: AVAuthorizationStatus) -> State {
        switch status {
        case .authorized: .allowed
        case .denied, .restricted: .denied
        default: .notAsked
        }
    }

    // MARK: Asking

    func requestNotifications() async {
        await Notifier.requestAuthorization()
        await refresh()
    }

    func requestMicrophone() async {
        NSApp.activate(ignoringOtherApps: true)
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        await refresh()
    }

    func requestSpeech() async {
        NSApp.activate(ignoringOtherApps: true)
        _ = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        await refresh()
    }

    func requestScreen() async {
        NSApp.activate(ignoringOtherApps: true)
        defaults.set(true, forKey: Self.askedScreen)
        CGRequestScreenCaptureAccess()
        await refresh()
    }

    func requestAccessibility() async {
        NSApp.activate(ignoringOtherApps: true)
        defaults.set(true, forKey: Self.askedAccessibility)
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        await refresh()
    }

    /// Touching each folder once is what makes macOS show its question, here with a reason instead of in the middle of a task.
    func requestFolders() async {
        NSApp.activate(ignoringOtherApps: true)
        var allowed = true
        for url in Self.folderURLs {
            let listing = await Task.detached { try? FileManager.default.contentsOfDirectory(atPath: url.path) }.value
            if listing == nil { allowed = false }
        }
        defaults.set(true, forKey: Self.askedFolders)
        defaults.set(allowed ? "allowed" : "denied", forKey: Self.folderAccess)
        await refresh()
    }

    func requestEverything() async {
        await requestNotifications()
        await requestMicrophone()
        await requestSpeech()
        await requestFolders()
        await requestScreen()
        if accessibility != .allowed { await requestAccessibility() }
    }
}

enum Relauncher {
    /// Some permissions, Screen Recording above all, only take effect in a fresh process.
    @MainActor
    static func restart() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
