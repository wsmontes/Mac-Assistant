import SwiftUI
import WhisperMacCore

@main
struct WhisperMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var queue = AppModel.queue

    var body: some Scene {
        MenuBarExtra {
            MenuBarView().environment(queue)
        } label: {
            Image(systemName: "waveform")
                .symbolEffect(.variableColor.iterative, isActive: queue.isRunning)
                .accessibilityLabel("Whisper Mac")
        }
        .menuBarExtraStyle(.window)

        Window("Whisper Mac", id: "main") {
            MainWindow().environment(queue)
        }
        .defaultSize(width: 820, height: 520)
        .launchedHidden()
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { queue.add(FilePicker.chooseMedia()) }
                    .keyboardShortcut("o")
            }
        }

        Settings {
            SettingsView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        applyDockPolicy()
        Notifier.requestAuthorization()
    }

    /// Files opened from Finder ("Open With", drop on the app icon) go straight to the queue.
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in AppModel.queue.add(urls) }
    }

    func applyDockPolicy() {
        let show = UserDefaults.standard.bool(forKey: DefaultsKey.showInDock)
        NSApp.setActivationPolicy(show ? .regular : .accessory)
    }
}

private extension Scene {
    /// A menu bar app should not open its window at launch. The API exists from macOS 15.
    func launchedHidden() -> some Scene {
        if #available(macOS 15.0, *) {
            return self.defaultLaunchBehavior(.suppressed)
        }
        return self
    }
}
