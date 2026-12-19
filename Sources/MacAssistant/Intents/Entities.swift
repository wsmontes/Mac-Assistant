import AppIntents
import AssistantCore
import CoreSpotlight
import UniformTypeIdentifiers

// What Spotlight, Shortcuts and Siri can see of Mac Assistant besides its actions: your apps and what it remembers.

// MARK: Apps the assistant built

struct MyAppEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "App", numericFormat: "\(placeholder: .int) apps")
    static let defaultQuery = MyAppQuery()

    var id: String
    var name: String
    var summary: String
    var symbol: String

    init(_ info: ExtensionInfo) {
        id = info.id
        name = info.displayName
        summary = info.manifest?.description ?? String(localized: "An app made by Mac Assistant")
        symbol = info.manifest?.icon ?? "square.grid.2x2"
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(summary)", image: .init(systemName: symbol))
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.title = name
        attributes.displayName = name
        attributes.contentDescription = summary
        attributes.keywords = ["app", "window", "Mac Assistant", name]
        return attributes
    }
}

struct MyAppQuery: EntityStringQuery {
    private func all() -> [MyAppEntity] { ExtensionStore().list().filter(\.isValid).map(MyAppEntity.init) }

    func entities(for identifiers: [String]) async throws -> [MyAppEntity] { all().filter { identifiers.contains($0.id) } }
    func suggestedEntities() async throws -> [MyAppEntity] { all() }
    func entities(matching string: String) async throws -> [MyAppEntity] {
        all().filter { $0.name.localizedCaseInsensitiveContains(string) || $0.summary.localizedCaseInsensitiveContains(string) }
    }
}

// MARK: Things it remembers

struct MemoryEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Memory", numericFormat: "\(placeholder: .int) memories")
    static let defaultQuery = MemoryQuery()

    var id: String
    var text: String
    var created: Date

    init(_ note: MemoryNote) {
        id = note.id
        text = note.text
        created = note.created
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(String(text.prefix(80)))", subtitle: "\(created.formatted(date: .abbreviated, time: .omitted))",
                              image: .init(systemName: "brain"))
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = String(text.prefix(80))
        attributes.textContent = text
        attributes.contentDescription = text
        attributes.contentCreationDate = created
        attributes.keywords = ["memory", "remember", "Mac Assistant"]
        return attributes
    }
}

struct MemoryQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [MemoryEntity] {
        MemoryStore().all().filter { identifiers.contains($0.id) }.map(MemoryEntity.init)
    }
    func suggestedEntities() async throws -> [MemoryEntity] {
        MemoryStore().all().sorted { $0.created > $1.created }.prefix(20).map(MemoryEntity.init)
    }
    func entities(matching string: String) async throws -> [MemoryEntity] {
        MemoryStore().search(string, limit: 25).map(MemoryEntity.init)
    }
}

// MARK: Keeping Spotlight current

/// Tells Spotlight what exists, so typing a memory or an app's name finds it. Only changes are re-indexed.
@MainActor
enum SpotlightIndex {
    private static var lastSignature = ""
    private static var task: Task<Void, Never>?

    static func start() {
        guard task == nil else { return }
        task = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
        }
    }

    private static var indexedApps: Set<String> = []
    private static var indexedNotes: Set<String> = []

    static func refresh() async {
        let apps = ExtensionStore().list().filter(\.isValid).map(MyAppEntity.init)
        let notes = MemoryStore().all().map(MemoryEntity.init)
        let signature = apps.map { "\($0.id):\($0.name):\($0.summary)" }.joined(separator: "|") + "#" + notes.map { "\($0.id):\($0.text.count)" }.joined(separator: "|")
        guard signature != lastSignature else { return }
        lastSignature = signature
        let index = CSSearchableIndex.default()
        do {
            // Indexing the same id again replaces it, so only ids that disappeared need deleting.
            // A type-wide delete fails with CSIndexErrorDomain -1000 on this system.
            let goneApps = indexedApps.subtracting(apps.map(\.id))
            let goneNotes = indexedNotes.subtracting(notes.map(\.id))
            if !goneApps.isEmpty { try await index.deleteAppEntities(identifiedBy: Array(goneApps), ofType: MyAppEntity.self) }
            if !goneNotes.isEmpty { try await index.deleteAppEntities(identifiedBy: Array(goneNotes), ofType: MemoryEntity.self) }
            if !apps.isEmpty { try await index.indexAppEntities(apps) }
            if !notes.isEmpty { try await index.indexAppEntities(notes) }
            indexedApps = Set(apps.map(\.id))
            indexedNotes = Set(notes.map(\.id))
        } catch {
            lastSignature = ""   // retry on the next pass
            NSLog("SpotlightIndex failed: %@", String(describing: error))
        }
    }
}
