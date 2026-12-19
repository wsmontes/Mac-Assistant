import AppKit
import AssistantCore
import ServiceManagement
import SwiftUI

/// First-run setup: the macOS permissions explained one by one, each asked in context, and a few choices.
struct SetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var permissions = Permissions()
    @State private var setup = SetupAssistant.shared
    @State private var key = ""
    @State private var working = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var follow = AppModel.companion.config.string("follow.mode")
    @AppStorage("setupCompleted") private var completed = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    group("How much I may do") { FreedomQuestion(keepsAnswer: true) }
                    group("Connect me") { connectionGroup }
                    group("So I can reach you") {
                        row("bell.badge", "Notifications", "Tell you when I need a decision or finish something while you are in another app.",
                            permissions.notifications, pane: nil, action: { await permissions.requestNotifications() })
                    }
                    group("For voice (optional)") {
                        row("mic", "Microphone", "Hear “Hey Mac”. Audio is processed on this Mac and never stored.",
                            permissions.microphone, pane: "Microphone", action: { await permissions.requestMicrophone() })
                        Divider().padding(.leading, 52)
                        row("waveform", "Speech Recognition", "Turn what you say into text, on this Mac.",
                            permissions.speech, pane: "SpeechRecognition", action: { await permissions.requestSpeech() })
                    }
                    group("For your files (optional)") {
                        row("folder", "Documents, Desktop and Downloads", "Read and organize files when you ask. macOS asks once for each folder.",
                            permissions.folders, pane: "FilesAndFolders", action: { await permissions.requestFolders() })
                    }
                    group("To work in other apps (optional)") {
                        row("cursorarrow.click.2", "Accessibility", "Click and type in other apps when you ask me to do something there.",
                            permissions.accessibility, pane: "Accessibility", action: { await permissions.requestAccessibility() })
                        Divider().padding(.leading, 52)
                        row("rectangle.dashed.badge.record", "Screen Recording", "Show a small live view of an app while I work in it, even in another Space.",
                            permissions.screen, pane: "ScreenCapture", action: { await permissions.requestScreen() })
                        if permissions.screen == .allowed {
                            HStack {
                                Text("If the live view stays black, reopen Mac Assistant once.").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("Reopen") { Relauncher.restart() }.controlSize(.small)
                            }
                            .padding(.horizontal, 14).padding(.bottom, 10)
                        }
                    }
                    group("To build new things (optional)") { toolsRow }
                    group("How you like it") {
                        VStack(alignment: .leading, spacing: 12) {
                            Picker("Follow along", selection: $follow) {
                                Text("Quiet").tag("quiet"); Text("Glance").tag("glance"); Text("Watch").tag("watch")
                            }
                            .pickerStyle(.segmented)
                            .onChange(of: follow) { try? AppModel.companion.config.set("follow.mode", .string(follow)) }
                            Text(followHelp).font(.caption).foregroundStyle(.secondary)
                            Toggle("Open Mac Assistant when I log in", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                        }
                        .padding(14)
                    }
                }
                .padding(28)
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 720)
        .task {
            if setup.connection == .unknown { Task { await setup.testEngine() } }
            while !Task.isCancelled { await permissions.refresh(); await setup.refreshTools(); try? await Task.sleep(nanoseconds: 2_000_000_000) }
        }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 14) {
            IconTile(symbol: "sparkle", size: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text("Welcome to Mac Assistant").font(.title.weight(.semibold))
                Text("Paste a key, allow what you want, and I’ll take care of the rest. Your voice is processed on this Mac. What you ask, and what I read to answer, goes to DeepSeek.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func group<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 0, content: content).surface(padding: 0)
        }
    }

    private func row(_ symbol: String, _ title: LocalizedStringKey, _ why: LocalizedStringKey, _ state: Permissions.State, pane: String?,
                     action: @escaping () async -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            IconTile(symbol: symbol, size: 34, tint: state == .allowed ? .green : .accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(why).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            switch state {
            case .allowed:
                Label("Allowed", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green).labelStyle(.titleAndIcon)
            case .notAsked:
                Button("Allow") { Task { await action() } }.controlSize(.regular).accessibilityHint(why)
            case .denied:
                Button("Open Settings") { NSWorkspace.shared.open(pane.map(Permissions.settingsURL) ?? Notifier.settingsURL) }
                    .controlSize(.regular).accessibilityHint("macOS has this turned off. Opens System Settings.")
            }
        }
        .padding(14)
        .accessibilityElement(children: .combine)
    }

    private var connectionGroup: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                IconTile(symbol: "key", size: 34, tint: setup.connection == .ready ? .green : .accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("DeepSeek key").font(.body.weight(.medium))
                    Text("The one thing I need from you. It stays in this Mac’s Keychain.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                switch setup.connection {
                case .ready: Label("Connected", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
                case .checking: ProgressView().controlSize(.small)
                default: Link("Get a key", destination: URL(string: "https://platform.deepseek.com/api_keys")!).font(.callout)
                }
            }
            if setup.connection != .ready {
                HStack {
                    SecureField("Paste your key here", text: $key).textFieldStyle(.roundedBorder).onSubmit(connect)
                    Button("Connect", action: connect).disabled(setup.connection == .checking || key.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if case .failed(let why) = setup.connection {
                Label(why, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if setup.connection == .ready {
                HStack(spacing: 8) {
                    if let entry = setup.pendingApproval {
                        ApprovalRow(entry: entry)
                    } else if setup.repairing {
                        ProgressView().controlSize(.small)
                        Text("Checking this Mac and fixing what I can…").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(summary).textSelection(.enabled).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if setup.pendingApproval == nil {
                        Spacer()
                        Button("Check and Repair") { Task { await setup.repair() } }.controlSize(.small).disabled(setup.repairing)
                    }
                }
            }
        }
        .padding(14)
    }

    private var toolsRow: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "hammer", size: 34, tint: setup.developerTools ? .green : .accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple’s developer tools").font(.body.weight(.medium))
                Text("Free, from Apple. I need them to build new windows and tools for you.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if setup.developerTools { Label("Ready", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green) }
            else { Button("Install") { Task { await DeveloperTools.requestInstall() } } }
        }
        .padding(14)
    }

    private var summary: AttributedString {
        let text = setup.repairSummary ?? String(localized: "Something not working? I can look for the problem and fix it.")
        return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    private func connect() {
        let value = key
        key = ""
        Task { await setup.connect(deepSeekKey: value) }
    }

    private var followHelp: String {
        switch follow {
        case "quiet": String(localized: "Only decisions and finished work reach you.")
        case "watch": String(localized: "Also shows a live view of any app I operate.")
        default: String(localized: "Adds the menu bar status and a Watch button when I work in another app.")
        }
    }

    private var footer: some View {
        HStack {
            if working { ProgressView().controlSize(.small) }
            Button("Allow Everything") {
                working = true
                Task { await permissions.requestEverything(); working = false }
            }
            .disabled(working)
            .help("Asks for each permission in turn. You can still say no to any of them.")
            Spacer()
            Text(permissions.recommendedDone ? String(localized: "You’re set.") : String(localized: "Notifications are recommended.")).font(.caption).foregroundStyle(.secondary)
            Button("Done") { completed = true; dismiss() }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 28).padding(.vertical, 14)
    }

    private func setLaunchAtLogin(_ enable: Bool) {
        do { if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { NSSound.beep() }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}
