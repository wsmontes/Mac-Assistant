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
            TelegramSettingsView()
                .tabItem { Label("Telegram", systemImage: "paperplane") }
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
    @AppStorage(DefaultsKey.quickShortcut) private var quickShortcut = QuickShortcut.optionSpace.rawValue
    @State private var shortcutWorks = true
    /// Only a choice made for this app counts, not the order of languages in System Settings.
    @State private var language = (UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"] as? [String])?.first ?? ""
    @State private var languageChanged = false
    @State private var checkUpdates = AppModel.companion.config.bool("updates.check")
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
                Toggle("Quick ask from any app", isOn: $quickPanel)
                    .onChange(of: quickPanel) { shortcutWorks = QuickPanelController.shared.applySettings() }
                Picker("Shortcut", selection: $quickShortcut) {
                    ForEach(QuickShortcut.allCases) { Text(verbatim: $0.label).tag($0.rawValue) }
                }
                .disabled(!quickPanel)
                .onChange(of: quickShortcut) { shortcutWorks = QuickPanelController.shared.applySettings() }
                if !shortcutWorks {
                    Label("macOS refused this combination. Another app may be using it, so choose a different one.", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                }
            } footer: {
                Text("Opens a small panel over whatever you are doing.")
            }
            Section {
                Picker("Interface language", selection: $language) {
                    Text("Same as macOS").tag("")
                    Text(verbatim: "English").tag("en")
                    Text(verbatim: "Português (Brasil)").tag("pt-BR")
                }
                .onChange(of: language) { _, code in
                    // The system reads this key when an app starts.
                    if code.isEmpty { UserDefaults.standard.removeObject(forKey: "AppleLanguages") } else { UserDefaults.standard.set([code], forKey: "AppleLanguages") }
                    languageChanged = true
                }
                if languageChanged {
                    HStack {
                        Text("The new language appears after Mac Assistant reopens.").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Reopen") { Relauncher.restart() }.controlSize(.small)
                    }
                }
            }
            Section {
                Toggle("Look for new versions", isOn: $checkUpdates)
                    .onChange(of: checkUpdates) { _, on in
                        Log.attempt(.updates, "Save the update setting") { try AppModel.companion.config.set("updates.check", .bool(on)) }
                    }
                LabeledContent("Version \(UpdateChecker.currentVersion)") {
                    if let update = UpdateChecker.shared.available {
                        Button("Download \(update.version)…") { NSWorkspace.shared.open(update.page) }
                    } else if UpdateChecker.isSourceBuild {
                        Text("Built from source").foregroundStyle(.secondary)
                    } else {
                        Button("Check Now") { Task { await UpdateChecker.shared.check() } }.disabled(UpdateChecker.shared.checking)
                    }
                }
                if let problem = UpdateChecker.shared.problem { Text(problem).font(.callout).foregroundStyle(.orange) }
            } footer: {
                Text("Asks GitHub once a day. Nothing about you or this Mac is sent.")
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
        case "quiet": return String(localized: "Only approvals and finished work reach you. Nothing else interrupts.")
        case "watch": return String(localized: "Also shows a small floating window of any app the assistant operates, in any Space. Needs Screen Recording.")
        default: return String(localized: "Adds the menu bar status, and a notification with a Watch button when the assistant works in another app.")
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
            ? String(localized: "Apple’s on-device engine has no automatic language detection. Auto-detect uses your system language.")
            : (engine == .api ? String(localized: "The audio is uploaded to the address you configured.") : String(localized: "Whisper detects the language automatically."))
    }
}
