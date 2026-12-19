import AppIntents
import AssistantCore
import UniformTypeIdentifiers

// The actions Mac Assistant offers the system. They show up in Spotlight, the Shortcuts app and Siri.
// Anything that can change something goes through the same approval policy as the chat, so a shortcut can
// never do more than you would allow in the app.

private func readableFiles(_ files: [IntentFile]) throws -> [URL] {
    try files.map { file in
        if let url = file.fileURL { return url }
        let name = file.filename.isEmpty ? UUID().uuidString : file.filename
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("intent-\(UUID().uuidString)-\(name)")
        try file.data.write(to: url)
        return url
    }
}

struct AskAssistantIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Mac Assistant"
    static let description = IntentDescription("Ask the assistant a question or give it a task. It can use files you pass in.",
                                               categoryName: "Assistant", searchKeywords: ["ask", "assistant", "AI", "chat"])
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Question", requestValueDialog: "What would you like to ask?")
    var question: String

    @Parameter(title: "Files", description: "Files the assistant should look at.", supportedContentTypes: [.item])
    var files: [IntentFile]?

    static var parameterSummary: some ParameterSummary { Summary("Ask Mac Assistant \(\.$question)") { \.$files } }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        var prompt = question
        let urls = try readableFiles(files ?? [])
        if !urls.isEmpty { prompt += "\n\nAttached:\n" + urls.map { "- \($0.path)" }.joined(separator: "\n") }
        AppModel.lastSend = Date()
        let answer = await AppModel.agent.askAndWait(prompt)
        let text = answer.isEmpty ? String(localized: "I have nothing to add.") : answer
        return .result(value: text, dialog: IntentDialog(stringLiteral: String(text.prefix(700))))
    }
}

struct TranscribeFilesIntent: AppIntent {
    static let title: LocalizedStringResource = "Transcribe Audio or Video"
    static let description = IntentDescription("Turn recordings into text on this Mac, with the engine chosen in Settings.",
                                               categoryName: "Transcription", searchKeywords: ["transcribe", "speech", "audio", "video", "subtitles"])
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Recordings", supportedContentTypes: [.audio, .movie])
    var files: [IntentFile]

    static var parameterSummary: some ParameterSummary { Summary("Transcribe \(\.$files)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let urls = try readableFiles(files)
        let settings = TranscriptionSettings.fromDefaults()
        let engine = Engines.make(settings)
        var parts: [String] = []
        for url in urls {
            let segments = try await engine.transcribe(fileURL: url, language: settings.languageCode)
            let text = segments.map(\.text).joined(separator: " ")
            parts.append(urls.count > 1 ? "\(url.lastPathComponent)\n\(text)" : text)
        }
        let result = parts.joined(separator: "\n\n")
        return .result(value: result, dialog: IntentDialog(stringLiteral: result.isEmpty ? String(localized: "I could not hear any speech.") : String(result.prefix(700))))
    }
}

struct RememberIntent: AppIntent {
    static let title: LocalizedStringResource = "Remember This"
    static let description = IntentDescription("Save a fact or preference for the assistant to remember.", categoryName: "Memory",
                                               searchKeywords: ["remember", "memory", "note"])

    @Parameter(title: "What to remember", requestValueDialog: "What should I remember?")
    var fact: String

    static var parameterSummary: some ParameterSummary { Summary("Remember \(\.$fact)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        _ = try MemoryStore().remember(fact)
        await SpotlightIndex.refresh()
        return .result(dialog: "Got it. I’ll remember that.")
    }
}

struct CatchMeUpIntent: AppIntent {
    static let title: LocalizedStringResource = "Catch Me Up"
    static let description = IntentDescription("A short summary of what the assistant did in the last day.", categoryName: "Assistant",
                                               searchKeywords: ["summary", "activity", "what happened"])

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let events = AppModel.activity.recent(limit: 60, since: Date().addingTimeInterval(-86_400))
        guard !events.isEmpty else { return .result(value: String(localized: "Nothing yet."), dialog: "Nothing yet. I haven’t done anything in the last day.") }
        let lines = events.reversed().map { "\($0.time.formatted(date: .omitted, time: .shortened)) \($0.kind.rawValue): \(friendlyStep($0.text))\($0.ok ? "" : " (did not succeed)")" }
        let summary = await Notifier.narrator().catchUp(events: lines, fallback: String(localized: "\(events.count) things in the last day."))
        return .result(value: summary, dialog: IntentDialog(stringLiteral: summary))
    }
}

enum AssistantSection: String, AppEnum {
    case assistant, memory, routines, activity

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Section")
    static let caseDisplayRepresentations: [AssistantSection: DisplayRepresentation] = [
        .assistant: DisplayRepresentation(title: "Assistant", image: .init(systemName: "sparkle")),
        .memory: DisplayRepresentation(title: "Memory", image: .init(systemName: "brain")),
        .routines: DisplayRepresentation(title: "Routines", image: .init(systemName: "clock")),
        .activity: DisplayRepresentation(title: "Activity", image: .init(systemName: "list.bullet.rectangle")),
    ]

    var item: SidebarItem {
        switch self {
        case .assistant: .assistant
        case .memory: .memory
        case .routines: .routines
        case .activity: .activity
        }
    }
}

struct OpenAssistantIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Mac Assistant"
    static let description = IntentDescription("Open the assistant, or go straight to Memory, Routines or Activity.", categoryName: "Assistant")
    static let openAppWhenRun = true

    @Parameter(title: "Section", default: .assistant)
    var section: AssistantSection

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$section) in Mac Assistant") }

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.show(section.item)
        return .result()
    }
}

// Opening things the assistant made or remembers, straight from Spotlight.

struct OpenMyAppIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open App"
    static let description = IntentDescription("Open a window the assistant built for you.", categoryName: "Apps")

    @Parameter(title: "App")
    var target: MyAppEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        if let problem = AppModel.extensions.openWindow(extensionID: target.id) { throw OpenFailure(message: problem) }
        return .result()
    }
}

struct OpenMemoryIntent: OpenIntent {
    static let title: LocalizedStringResource = "Show Memory"
    static let description = IntentDescription("Open what the assistant remembers.", categoryName: "Memory")

    @Parameter(title: "Memory")
    var target: MemoryEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.show(.memory)
        return .result()
    }
}

struct OpenFailure: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

// MARK: Spotlight and Siri phrases

struct MacAssistantShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskAssistantIntent(),
                    phrases: ["Ask \(.applicationName)", "Ask \(.applicationName) something", "Hey \(.applicationName)"],
                    shortTitle: "Ask", systemImageName: "sparkle")
        AppShortcut(intent: CatchMeUpIntent(),
                    phrases: ["Catch me up with \(.applicationName)", "What did \(.applicationName) do"],
                    shortTitle: "Catch Me Up", systemImageName: "list.bullet.rectangle")
        AppShortcut(intent: RememberIntent(),
                    phrases: ["Remember with \(.applicationName)", "Tell \(.applicationName) to remember"],
                    shortTitle: "Remember", systemImageName: "brain")
        AppShortcut(intent: TranscribeFilesIntent(),
                    phrases: ["Transcribe with \(.applicationName)"],
                    shortTitle: "Transcribe", systemImageName: "waveform")
        AppShortcut(intent: OpenAssistantIntent(),
                    phrases: ["Open \(.applicationName)"],
                    shortTitle: "Open", systemImageName: "sparkles")
    }

    static let shortcutTileColor: ShortcutTileColor = .blue
}
