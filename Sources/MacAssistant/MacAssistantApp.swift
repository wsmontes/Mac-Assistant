import SwiftUI
import AssistantCore

@main
struct MacAssistantApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var queue = AppModel.queue
    @State private var library = AppModel.library
    @State private var navigation = AppModel.navigation
    @State private var agent = AppModel.agent
    @State private var extensions = AppModel.extensions

    var body: some Scene {
        MenuBarExtra {
            MenuBarView().environment(queue).environment(library).environment(navigation).environment(agent).environment(extensions)
        } label: {
            MenuBarIcon(isActive: queue.isRunning || library.current != nil, navigation: navigation)
        }
        .menuBarExtraStyle(.window)

        Window("Mac Assistant", id: "main") {
            MainWindow().environment(queue).environment(library).environment(navigation).environment(agent).environment(extensions)
        }
        .defaultSize(width: 820, height: 520)
        .launchedHidden()
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { AppModel.ingest(FilePicker.choose()) }
                    .keyboardShortcut("o")
            }
        }

        Settings {
            SettingsView().environment(agent)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        applyDockPolicy()
        Notifier.requestAuthorization()
        Task { @MainActor in
            _ = AppModel.extensions
            AppModel.companion.start()
            QuickPanelController.shared.isEnabled = UserDefaults.standard.object(forKey: DefaultsKey.quickPanel) as? Bool ?? true
        }
    }

    /// Files opened from Finder ("Open With", drop on the app icon) go straight to the queue.
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            AppModel.ingest(urls.filter(\.isFileURL))
            urls.filter { !$0.isFileURL }.forEach(AppModel.handle)
        }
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

/// The menu bar label is the one view that is always alive, so it also opens the main window on request.
private struct MenuBarIcon: View {
    let isActive: Bool
    let navigation: Navigation
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: "waveform")
            .symbolEffect(.variableColor.iterative, isActive: isActive)
            .accessibilityLabel("Mac Assistant")
            .onChange(of: navigation.windowRequest) {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
    }
}
