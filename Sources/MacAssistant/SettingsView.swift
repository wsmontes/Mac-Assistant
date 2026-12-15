import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications
import AssistantCore

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
            AISettingsView()
                .tabItem { Label("Assistant", systemImage: "sparkle") }
            CompanionSettingsView()
                .tabItem { Label("Voice", systemImage: "mic") }
            TranscriptionSettingsView()
                .tabItem { Label("Transcription", systemImage: "waveform") }
        }
        .frame(width: 520, height: 520)
    }
}

private struct GeneralSettings: View {
    @AppStorage(DefaultsKey.showInDock) private var showInDock = false
    @AppStorage(DefaultsKey.notify) private var notify = true
    @AppStorage(DefaultsKey.quickPanel) private var quickPanel = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var followTick = 0
    @Environment(\.openWindow) private var openWindow
    @State private var notificationStatus: UNAuthorizationStatus = .authorized

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                Toggle("Show in Dock", isOn: $showInDock)
                    .onChange(of: showInDock) { _, show in
                        NSApp.setActivationPolicy(show ? .regular : .accessory)
                    }
            } footer: {
                Text("Mac Assistant always stays available in the menu bar.")
            }
            Section {
                Toggle("Quick ask with ⌥Space", isOn: $quickPanel)
                    .onChange(of: quickPanel) { _, on in QuickPanelController.shared.isEnabled = on }
            } footer: {
                Text("Opens a small panel from any app. Turn this off if another app uses the same shortcut.")
            }
            Section {
                Button("Set Up and Repair…") { openWindow(id: "setup"); NSApp.activate(ignoringOtherApps: true) }
            } footer: {
                Text("Your DeepSeek key, every macOS permission and what it is for, and a check that lets the assistant fix its own problems.")
            }
            Section {
                Picker("Follow along", selection: followBinding) {
                    Text("Quiet").tag("quiet")
                    Text("Glance").tag("glance")
                    Text("Watch").tag("watch")
                }
                .pickerStyle(.segmented)
                Toggle("Notify when something finishes or needs you", isOn: $notify)
                if notificationStatus != .authorized && notificationStatus != .provisional {
                    HStack {
                        Label("macOS has notifications \(Notifier.authorizationName(notificationStatus)) for Mac Assistant.", systemImage: "bell.slash")
                            .font(.callout).foregroundStyle(.orange)
                        Spacer()
                        Button("Open Settings") { NSWorkspace.shared.open(Notifier.settingsURL) }.controlSize(.small)
                    }
                }
                Toggle("Let the assistant’s model write notification text", isOn: narrateBinding)
            } header: {
                Text("Following the assistant")
            } footer: {
                Text(followHelp)
            }
        }
        .formStyle(.grouped)
        .task { notificationStatus = await Notifier.authorization() }
    }

    private var followBinding: Binding<String> {
        Binding(get: { AppModel.companion.config.string("follow.mode") },
                set: { try? AppModel.companion.config.set("follow.mode", .string($0)); followTick += 1 })
    }

    private var narrateBinding: Binding<Bool> {
        Binding(get: { AppModel.companion.config.bool("notifications.narrate") },
                set: { try? AppModel.companion.config.set("notifications.narrate", .bool($0)); followTick += 1 })
    }

    private var followHelp: String {
        _ = followTick
        switch AppModel.companion.config.string("follow.mode") {
        case "quiet": return "Only approvals and finished work reach you. Nothing else interrupts."
        case "watch": return "Also shows a small floating window of any app the assistant operates, in any Space. Needs Screen Recording."
        default: return "Adds the menu bar status, and a notification with a Watch button when the assistant works in another app."
        }
    }

    private func setLaunchAtLogin(_ enable: Bool) {
        do {
            if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSSound.beep()
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

private struct TranscriptionSettingsView: View {
    @AppStorage(DefaultsKey.engine) private var engineRaw = EngineID.apple.rawValue
    @AppStorage(DefaultsKey.model) private var modelRaw = WhisperModel.base.rawValue
    @AppStorage(DefaultsKey.language) private var language = TranscriptionLanguage.auto

    private var engine: EngineID { EngineID(rawValue: engineRaw) ?? .apple }

    var body: some View {
        Form {
            Section {
                Picker("Engine", selection: $engineRaw) {
                    ForEach(EngineID.allCases.filter(\.isAvailable)) { Text($0.displayName).tag($0.rawValue) }
                }
                if engine == .api {
                    Text("Set the address and key in the Assistant tab.").font(.callout).foregroundStyle(.secondary)
                }
                if engine == .whisper {
                    Picker("Model", selection: $modelRaw) {
                        ForEach(WhisperModel.allCases) { Text($0.menuName).tag($0.rawValue) }
                    }
                }
                Picker("Language", selection: $language) {
                    ForEach(TranscriptionLanguage.all) { Text($0.name).tag($0.code) }
                }
            } footer: {
                Text(footer)
            }
            if engine == .whisper {
                Section {
                    Button("Show Downloaded Models in Finder") {
                        try? FileManager.default.createDirectory(at: ModelStore.downloadRoot, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(ModelStore.downloadRoot)
                    }
                } footer: {
                    Text("Models marked ✓ are included in the app. Others download once, then work offline.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var footer: String {
        engine == .apple
            ? "Apple’s on-device engine has no automatic language detection. Auto-detect uses your system language."
            : (engine == .api ? "The audio is uploaded to the address you configured." : "Whisper detects the language automatically.")
    }
}
