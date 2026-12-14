import AVFoundation
import AppKit
import Observation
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

    private let defaults = UserDefaults.standard
    private static let askedScreen = "askedScreenRecording"
    private static let askedFolders = "askedFolders"

    static let folderURLs: [URL] = ["Documents", "Desktop", "Downloads"].map {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent($0)
    }

    static func settingsURL(_ pane: String) -> URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)")!
    }

    var recommendedDone: Bool { notifications == .allowed }

    // MARK: Reading state (never shows a prompt)

    func refresh() async {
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
        if defaults.bool(forKey: Self.askedFolders) {
            // After the prompts were answered, listing a folder no longer prompts. It either works or it does not.
            folders = Self.folderURLs.allSatisfy { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) != nil } ? .allowed : .denied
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

    /// Touching each folder once is what makes macOS show its question, here with a reason instead of in the middle of a task.
    func requestFolders() async {
        NSApp.activate(ignoringOtherApps: true)
        for url in Self.folderURLs {
            _ = await Task.detached { try? FileManager.default.contentsOfDirectory(atPath: url.path) }.value
        }
        defaults.set(true, forKey: Self.askedFolders)
        await refresh()
    }

    func requestEverything() async {
        await requestNotifications()
        await requestMicrophone()
        await requestSpeech()
        await requestFolders()
        await requestScreen()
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
