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
    @State private var dailyLimit = AppModel.companion.config.int("spend.dailyLimit")
    @State private var learns = AppModel.companion.config.bool("memory.learn")
    @State private var suggests = AppModel.companion.config.bool("home.suggestions")
    @State private var folders = Mind.shared.folderNames ?? []
    @State private var reviews = AppModel.companion.config.bool("monitors.review")
    @State private var repairs = AppModel.companion.config.bool("monitors.repair")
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
                Text(routines.isEmpty ? String(localized: "Ask the assistant to remind you or check something on a schedule.") : String(localized: "Each run is one model call."))
            }
            Section {
                LabeledContent("Spent today") { Text(AppModel.usage.day().spend, format: .currency(code: "USD")) }
                Stepper(value: $dailyLimit, in: 0...500) {
                    LabeledContent("Daily limit") { if dailyLimit == 0 { Text("None") } else { Text(dailyLimit, format: .currency(code: "USD").precision(.fractionLength(0))) } }
                }
                .onChange(of: dailyLimit) { _, value in save("spend.dailyLimit", .number(Double(value))) }
            } header: { Text("Spending") } footer: {
                Text("When the limit is reached, routines and tasks from other agents wait until tomorrow. What you ask for yourself still runs, except that in Unsupervised mode work under way pauses too. The amount is what the engine reports.")
            }
            Section {
                Toggle("Learn from conversations", isOn: $learns).onChange(of: learns) { _, on in save("memory.learn", .bool(on)) }
                Toggle("Suggest what to do next", isOn: $suggests).onChange(of: suggests) { _, on in save("home.suggestions", .bool(on)) }
                ForEach(["Documents", "Desktop", "Downloads"], id: \.self) { name in
                    Toggle(isOn: Binding(get: { folders.contains(name) }, set: { on in
                        folders = ["Documents", "Desktop", "Downloads"].filter { $0 == name ? on : folders.contains($0) }
                        Mind.shared.setFolders(folders)
                    })) { Text("Use file names from \(FileManager.default.displayName(atPath: NSHomeDirectory() + "/" + name))") }
                    .disabled(!suggests)
                }
            } header: { Text("Memory and suggestions") } footer: {
                Text("Learning reads only what you wrote, and suggestions read only names and dates of files, never their contents. Both use the AI model a few times a day. See and change what I know under Memory.")
            }
            Section {
                Toggle("Check finished background work", isOn: $reviews).onChange(of: reviews) { _, on in save("monitors.review", .bool(on)) }
                Toggle("Repair its own tools", isOn: $repairs).onChange(of: repairs) { _, on in save("monitors.repair", .bool(on)) }
            } header: { Text("Monitors") } footer: {
                Text("Only in Unsupervised mode. A second model looks at each background task before it counts as done, and a broken tool it made is repaired, at most twice a day.")
            }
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
