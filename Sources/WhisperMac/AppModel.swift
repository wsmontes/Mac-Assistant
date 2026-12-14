import AppKit
import SwiftUI
import UserNotifications
import WhisperMacCore

enum DefaultsKey {
    static let engine = "engine"
    static let model = "model"
    static let language = "language"
    static let showInDock = "showInDock"
    static let notify = "notifyWhenFinished"
}

extension TranscriptionSettings {
    static func fromDefaults() -> TranscriptionSettings {
        let d = UserDefaults.standard
        var engine = EngineID(rawValue: d.string(forKey: DefaultsKey.engine) ?? "") ?? .apple
        if !engine.isAvailable { engine = .whisper }
        return TranscriptionSettings(
            engine: engine,
            model: WhisperModel(rawValue: d.string(forKey: DefaultsKey.model) ?? "") ?? .base,
            language: d.string(forKey: DefaultsKey.language) ?? TranscriptionLanguage.auto
        )
    }
}

/// App-wide state shared by the menu bar popover, the main window and the app delegate.
@MainActor
enum AppModel {
    static let queue: JobQueue = {
        let queue = JobQueue(settingsProvider: TranscriptionSettings.fromDefaults)
        queue.onJobFinished = { Notifier.jobFinished($0) }
        return queue
    }()
}

enum Notifier {
    /// Notifications need a real app bundle, so they are skipped under `swift run`.
    private static var available: Bool { Bundle.main.bundleIdentifier != nil }

    static func requestAuthorization() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    @MainActor
    static func jobFinished(_ job: TranscriptionJob) {
        guard available, UserDefaults.standard.object(forKey: DefaultsKey.notify) as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        switch job.state {
        case .finished:
            content.title = "Transcription ready"
            content.body = job.title
        case .failed(let message):
            content.title = "Transcription failed"
            content.body = "\(job.title): \(message)"
        default: return
        }
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: job.id.uuidString, content: content, trigger: nil))
    }
}

enum FilePicker {
    @MainActor
    static func chooseMedia() -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose audio or video files to transcribe"
        return panel.runModal() == .OK ? panel.urls : []
    }
}

extension Segment {
    var startLabel: String {
        let total = Int(start)
        let h = total / 3600, m = (total / 60) % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
