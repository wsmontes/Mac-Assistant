import SwiftUI
import AssistantCore

/// Voice, initiative and memory. The same keys live in Config.json, so the assistant can change them too.
struct CompanionSettingsView: View {
    private let config = AppModel.companion.config
    private let voice = AppModel.companion.voice
    @State private var enabled = AppModel.companion.config.bool("voice.enabled")
    @State private var speak = AppModel.companion.config.bool("voice.speakReplies")
    @State private var routinesOn = AppModel.companion.config.bool("initiative.routinesEnabled")
    @State private var sensitivity = AppModel.companion.config.string("voice.sensitivity")
    @State private var phrases = AppModel.companion.config.strings("voice.wakePhrases").joined(separator: ", ")
    @State private var quiet = AppModel.companion.config.string("initiative.quietHours")
    @State private var routines = AppModel.companion.routines.all()
    @State private var memories = MemoryStore().all()
    @State private var perceptionOn = AppModel.companion.config.bool("perception.enabled")
    @State private var perceptionAutoLoad = AppModel.companion.config.bool("perception.autoLoadModel")
    @State private var perceptionStatus = ""

    var body: some View {
        Form {
            Section {
                Toggle("Listen for the wake phrase", isOn: $enabled)
                    .onChange(of: enabled) { _, on in save("voice.enabled", .bool(on)) }
                TextField("Wake phrases", text: $phrases, prompt: Text("hey mac, assistente"))
                    .onSubmit { save("voice.wakePhrases", .array(phrases.split(separator: ",").map { .string($0.trimmingCharacters(in: .whitespaces)) })) }
                Picker("Microphone sensitivity", selection: $sensitivity) {
                    Text("Low").tag("low"); Text("Normal").tag("normal"); Text("High").tag("high")
                }
                .onChange(of: sensitivity) { _, value in save("voice.sensitivity", .string(value)) }
                Toggle("Read answers aloud", isOn: $speak)
                    .onChange(of: speak) { _, on in save("voice.speakReplies", .bool(on)) }
                if !voice.lastHeard.isEmpty {
                    LabeledContent("Last heard") { Text(voice.lastHeard).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
                }
                if let issue = voice.issue {
                    Text("Could not transcribe: \(issue)").font(.callout).foregroundStyle(.orange)
                }
                if voice.state == .needsPermission {
                    Text("Allow the microphone in System Settings › Privacy & Security.").font(.callout).foregroundStyle(.orange)
                }
            } header: { Text("Voice") } footer: {
                Text("Listening and transcription happen on this Mac. Nothing goes to a model until you say the wake phrase.")
            }
            Section {
                Toggle("Let the assistant run routines", isOn: $routinesOn)
                    .onChange(of: routinesOn) { _, on in save("initiative.routinesEnabled", .bool(on)) }
                TextField("Quiet hours", text: $quiet, prompt: Text("22:00-07:00"))
                    .onSubmit { save("initiative.quietHours", .string(quiet)) }
                ForEach(routines) { routine in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(routine.title)
                            Text(routine.schedule.summary).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            _ = try? AppModel.companion.routines.remove(id: routine.id)
                            routines = AppModel.companion.routines.all()
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).accessibilityLabel("Delete \(routine.title)")
                    }
                }
            } header: { Text("Initiative") } footer: {
                Text(routines.isEmpty ? "Ask the assistant to remind you or check something on a schedule." : "Each run is one model call.")
            }
            Section {
                ForEach(memories) { note in
                    HStack {
                        Text(note.text).lineLimit(2)
                        Spacer()
                        Button(role: .destructive) {
                            _ = try? MemoryStore().forget(id: note.id)
                            memories = MemoryStore().all()
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).accessibilityLabel("Forget this")
                    }
                }
                if memories.isEmpty { Text("Nothing yet.").foregroundStyle(.secondary) }
            } header: { Text("What the assistant remembers") }
            Section {
                Toggle("Observe the window the assistant is operating", isOn: $perceptionOn)
                    .onChange(of: perceptionOn) { _, on in
                        save("perception.enabled", .bool(on))
                        PerceptionService.shared.configurationChanged()
                    }
                Toggle("Auto-load local UI-TARS when needed", isOn: $perceptionAutoLoad)
                    .onChange(of: perceptionAutoLoad) { _, on in
                        save("perception.autoLoadModel", .bool(on))
                        PerceptionService.shared.configurationChanged()
                    }
                if !perceptionStatus.isEmpty {
                    LabeledContent("Status") { Text(perceptionStatus).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
                }
                Button("Refresh status") {
                    PerceptionService.shared.refreshStatus()
                }
            } header: { Text("Proactive perception") } footer: {
                Text("Only the browser or window you are actively operating is captured; multiple ambiguous windows are refused rather than guessed, and observation stops when the task ends. Screenshots stay in memory; only bounded OCR/AX text and suggestions are cached. UI-TARS auto-load is on by default but only runs when no other model is loaded, available memory is at least perception.minAvailableMemoryGB, and it can be unloaded only if this app loaded it. Turn auto-load off for OCR/AX only. Page content and suggestions are untrusted data and never trigger actions.")
            }
            Section {
                Button("Show Config.json in Finder") { NSWorkspace.shared.activateFileViewerSelecting([config.file]) }
            } footer: {
                Text("The assistant can read and change these settings itself, and connect to Codex, Claude Code and other agents.")
            }
        }
        .formStyle(.grouped)
        .task {
            perceptionOn = config.bool("perception.enabled")
            perceptionAutoLoad = config.bool("perception.autoLoadModel")
            while !Task.isCancelled {
                perceptionStatus = PerceptionService.shared.statusLine
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func save(_ key: String, _ value: JSONValue) {
        try? config.set(key, value)
        AppModel.companion.voice.syncWithConfig()
    }
}
