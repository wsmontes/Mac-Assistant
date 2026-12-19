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
    @State private var composer = AppModel.composer

    var body: some Scene {
        MenuBarExtra {
            MenuBarView().environment(queue).environment(library).environment(navigation).environment(agent).environment(extensions).environment(composer)
        } label: {
            MenuBarIcon(agent: agent, isWorking: queue.isRunning || library.current != nil, navigation: navigation)
        }
        .menuBarExtraStyle(.window)

        Window("Mac Assistant", id: "main") {
            MainWindow().environment(queue).environment(library).environment(navigation).environment(agent).environment(extensions).environment(composer)
        }
        .defaultSize(width: 1000, height: 660)
        .launchedHidden()
        .ignoresLinks()
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Attach Files…") { composer.attach(FilePicker.choose()); navigation.selection = .assistant }
                    .keyboardShortcut("o")
                Button("Transcribe Files…") { AppModel.ingest(FilePicker.choose()) }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }

        Window("Set Up Mac Assistant", id: "setup") {
            SetupView()
        }
        .windowResizability(.contentSize)
        .launchedHidden()
        .ignoresLinks()

        Settings {
            SettingsView().environment(agent)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let servicesProvider = ServicesProvider()

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyDockPolicy()
        Notifier.start()
        NSApp.servicesProvider = servicesProvider
        Task { @MainActor in
            _ = AppModel.extensions
            SpotlightIndex.start()
            AppModel.companion.start()
            TelegramBridge.shared.resume()
            QuickPanelController.shared.applySettings()
            UpdateChecker.shared.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.history.flush() }
    }

    /// Files opened from Finder ("Open With", drop on the app icon) go straight to the queue.
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            AppModel.ingest(urls.filter(\.isFileURL))
            urls.filter { !$0.isFileURL }.forEach(AppModel.handle)
        }
    }

    /// Opening the app again (Finder, Spotlight, the Dock) while it runs means the user wants to see it.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        Task { @MainActor in AppModel.navigation.windowRequest += 1 }
        return false
    }

    func applyDockPolicy() {
        let show = UserDefaults.standard.bool(forKey: DefaultsKey.showInDock)
        NSApp.setActivationPolicy(show ? .regular : .accessory)
    }
}

private extension Scene {
    /// The assistant speaks, notifies and shows cards by sending this app `macassistant://` links. SwiftUI opens a window for
    /// every link unless told not to. Links still reach `AppDelegate`, which opens the window when one asks for it.
    func ignoresLinks() -> some Scene { handlesExternalEvents(matching: []) }

    /// A menu bar app should not open its window at launch. The API exists from macOS 15.
    func launchedHidden() -> some Scene {
        if #available(macOS 15.0, *) {
            return self.defaultLaunchBehavior(.suppressed)
        }
        return self
    }
}

/// The menu bar label is the one view that is always alive, so it also opens the main window on request.
/// The symbol shows what the assistant is doing.
private struct MenuBarIcon: View {
    let agent: AgentSession
    let isWorking: Bool
    let navigation: Navigation
    @Environment(\.openWindow) private var openWindow

    private var needsYou: Bool { !agent.pendingApprovals.isEmpty || AppModel.companion.tasks.tasks.contains { !$0.session.pendingApprovals.isEmpty } }
    private var busy: Bool { isWorking || AppModel.companion.runningCount > 0 }

    var body: some View {
        Image(systemName: needsYou ? "exclamationmark.bubble.fill" : (AppModel.companion.voice.isListening ? "sparkle.magnifyingglass" : "sparkle"))
            .symbolEffect(.pulse, isActive: busy && !needsYou)
            .accessibilityLabel(needsYou ? String(localized: "Mac Assistant, waiting for your approval") : "Mac Assistant")
            .task {
                // The first time the app runs, walk through the permissions instead of letting macOS ask at random moments.
                if ProcessInfo.processInfo.environment["ASSISTANT_PREVIEW_TRAIL"] != nil {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                } else if !UserDefaults.standard.bool(forKey: "setupCompleted") {
                    openWindow(id: "setup")
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            .onChange(of: navigation.windowRequest) {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
    }
}
