import AppKit
import AssistantCore
import ServiceManagement
import SwiftUI

/// First-run setup: the macOS permissions explained one by one, each asked in context, and a few choices.
struct SetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var permissions = Permissions()
    @State private var working = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var follow = AppModel.companion.config.string("follow.mode")
    @AppStorage("setupCompleted") private var completed = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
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
                    group("To watch other apps (optional)") {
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
                    group("The assistant") {
                        engineRow
                    }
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
            while !Task.isCancelled { await permissions.refresh(); try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 14) {
            IconTile(symbol: "sparkle", size: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text("Welcome to Mac Assistant").font(.title.weight(.semibold))
                Text("A few permissions, so I can reach you and work for you. Everything stays on this Mac unless you choose a cloud model.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 0, content: content).surface(padding: 0)
        }
    }

    private func row(_ symbol: String, _ title: String, _ why: String, _ state: Permissions.State, pane: String?,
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

    private var engineRow: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "cpu", size: 34, tint: AgentSettings.ompURL == nil ? .orange : .green)
            VStack(alignment: .leading, spacing: 2) {
                Text("OMP").font(.body.weight(.medium))
                Text(AgentSettings.ompURL == nil ? "The assistant thinks through OMP, and it isn’t installed yet."
                                                 : "Found, and ready to use with the login you already have.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if AgentSettings.ompURL == nil {
                Button("Get OMP") { NSWorkspace.shared.open(URL(string: "https://github.com/can1357/oh-my-pi")!) }
            } else {
                Label("Ready", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
            }
        }
        .padding(14)
    }

    private var followHelp: String {
        switch follow {
        case "quiet": "Only decisions and finished work reach you."
        case "watch": "Also shows a live view of any app I operate."
        default: "Adds the menu bar status and a Watch button when I work in another app."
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
            Text(permissions.recommendedDone ? "You’re set." : "Notifications are recommended.").font(.caption).foregroundStyle(.secondary)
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
