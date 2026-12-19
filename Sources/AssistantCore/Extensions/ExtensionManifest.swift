import Foundation

public struct ExtensionPermissions: Codable, Equatable, Sendable {
    public var folders: [String]
    public var network: [String]
    public var scripts: Bool
    public var notifications: Bool

    public init(folders: [String] = [], network: [String] = [], scripts: Bool = false, notifications: Bool = false) {
        self.folders = folders
        self.network = network
        self.scripts = scripts
        self.notifications = notifications
    }

    public var isEmpty: Bool { folders.isEmpty && network.isEmpty && !scripts && !notifications }

    /// Plain-language lines for the approval dialog.
    public var summary: [String] {
        var lines: [String] = []
        for folder in folders { lines.append("Read and write files in \(folder)") }
        for host in network { lines.append("Connect to \(host)") }
        if scripts { lines.append("Run its own scripts on this Mac") }
        if notifications { lines.append("Show notifications") }
        return lines
    }

    enum CodingKeys: String, CodingKey { case folders, network, scripts, notifications }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        folders = try c.decodeIfPresent([String].self, forKey: .folders) ?? []
        network = try c.decodeIfPresent([String].self, forKey: .network) ?? []
        scripts = try c.decodeIfPresent(Bool.self, forKey: .scripts) ?? false
        notifications = try c.decodeIfPresent(Bool.self, forKey: .notifications) ?? false
    }
}

public struct ExtensionWindow: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var entry: String
    public var width: Int?
    public var height: Int?
    public var resizable: Bool?
}

public struct ExtensionTool: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var description: String
    public var command: [String]
    public var inputSchema: JSONValue?
    public var timeoutSeconds: Int?
    public var id: String { name }
}

public struct AutomationBatch: Codable, Equatable, Sendable {
    /// Folder to walk, including subfolders. May use `{{input.x}}`.
    public var folder: String
    /// Lowercase file extensions without the dot. Empty or missing means every file.
    public var extensions: [String]?
}

public struct AutomationStep: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    /// A tool of this extension, or `other-extension/tool`.
    public var tool: String
    public var input: JSONValue?
    public var continueOnError: Bool?
}

/// A declarative pipeline: ordered tool calls, optionally repeated for every file in a folder.
public struct ExtensionAutomation: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var description: String?
    public var inputSchema: JSONValue?
    public var batch: AutomationBatch?
    public var steps: [AutomationStep]
}

public struct ExtensionManifest: Codable, Equatable, Sendable {
    public var schema: Int
    public var id: String
    public var name: String
    public var version: String
    public var description: String?
    public var icon: String?
    public var permissions: ExtensionPermissions?
    public var windows: [ExtensionWindow]?
    public var tools: [ExtensionTool]?
    public var automations: [ExtensionAutomation]?
    /// Its tools run inside the system's sandbox: no network unless `permissions.network` names hosts, writing only in its data folder and `permissions.folders`.
    public var sandbox: Bool?

    public var allPermissions: ExtensionPermissions { permissions ?? ExtensionPermissions() }
}

/// An extension folder as found on disk, valid or not.
public struct ExtensionInfo: Identifiable, Sendable {
    public var id: String { directory.lastPathComponent }
    public var directory: URL
    public var manifest: ExtensionManifest?
    public var problems: [String]

    public var isValid: Bool { manifest != nil && problems.isEmpty }
    public var displayName: String { manifest?.name ?? id }
}
