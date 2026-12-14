import Foundation

/// Something the assistant shows instead of (or next to) text: a small self-contained web page in a floating panel.
public struct StageScene: Codable, Equatable, Sendable {
    public enum Placement: String, Codable, Sendable, CaseIterable { case center, corner, top, fullscreen }
    public var id: String
    public var title: String
    public var html: String
    public var width: Int
    public var height: Int
    public var placement: Placement
    /// Seconds before the panel fades out by itself. 0 keeps it until closed.
    public var seconds: Int
    /// A system sound to play when it appears (Glass, Tink, Pop, Hero, Submarine…).
    public var sound: String?
    /// Read this aloud while showing.
    public var narration: String?
    public var haptic: Bool
}

/// Scenes are files, so the tool server can write one and the app can show it; past scenes can be shown again.
public final class StageStore: @unchecked Sendable {
    public let root: URL

    public init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Stage", isDirectory: true)) {
        self.root = root
    }

    public static let sounds = ["Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink"]

    public func save(title: String, html: String, width: Int = 420, height: Int = 300, placement: StageScene.Placement = .center,
                     seconds: Int = 0, sound: String? = nil, narration: String? = nil, haptic: Bool = true) throws -> StageScene {
        guard !html.isEmpty else { throw StageError("html is empty.") }
        guard html.utf8.count <= 2_000_000 else { throw StageError("html is larger than 2 MB.") }
        if let sound, !Self.sounds.contains(sound) { throw StageError("sound must be one of \(Self.sounds.joined(separator: ", ")).") }
        let scene = StageScene(id: String(UUID().uuidString.prefix(8)).lowercased(), title: title, html: html,
                               width: min(max(width, 160), 1600), height: min(max(height, 100), 1200), placement: placement,
                               seconds: min(max(seconds, 0), 3600), sound: sound, narration: narration, haptic: haptic)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(scene).write(to: file(scene.id), options: .atomic)
        try prune(keep: 50)
        return scene
    }

    public func load(_ id: String) -> StageScene? {
        guard id.range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil, let data = try? Data(contentsOf: file(id)) else { return nil }
        return try? JSONDecoder().decode(StageScene.self, from: data)
    }

    /// Newest first.
    public func recent(limit: Int = 20) -> [StageScene] {
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "json" }
            .sorted { modified($0) > modified($1) }
            .prefix(limit)
            .compactMap { load($0.deletingPathExtension().lastPathComponent) }
    }

    private func file(_ id: String) -> URL { root.appendingPathComponent("\(id).json") }

    private func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func prune(keep: Int) throws {
        let files = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { modified($0) > modified($1) }
        for old in files.dropFirst(keep) { try? FileManager.default.removeItem(at: old) }
    }
}

public struct StageError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
