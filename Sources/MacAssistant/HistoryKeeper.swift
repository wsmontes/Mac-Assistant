import AssistantCore
import Foundation

/// Writes conversations and transcripts to disk in the background, in order.
@MainActor
final class HistoryKeeper {
    let store: HistoryStore?
    private let queue = DispatchQueue(label: "com.wsmontes.mac-assistant.history", qos: .utility)

    init() { store = Log.attempt(.history, "Open the history") { try HistoryStore() } }

    private func write(_ what: String, _ body: @escaping @Sendable (HistoryStore) throws -> Void) {
        guard let store else { return }
        queue.async { Log.attempt(.history, what) { try body(store) } }
    }

    private var enabled: Bool { ConfigStore().bool("history.enabled") }

    func save(_ conversation: SavedConversation) {
        guard enabled else { return }
        write("Save a conversation") { try $0.save(conversation) }
    }

    func save(_ transcript: SavedTranscript) {
        guard enabled else { return }
        write("Save a transcript") { try $0.save(transcript) }
    }

    func deleteTranscript(_ id: UUID) { write("Delete a transcript") { try $0.deleteTranscript(id) } }

    /// Waits for what is still being written, before the app closes.
    func flush() { queue.sync {} }
}
