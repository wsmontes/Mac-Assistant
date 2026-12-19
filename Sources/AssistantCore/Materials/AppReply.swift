import Foundation

/// How the app answers the tool server about things only it can do: a small file named by a token the server made up.
public enum AppReply {
    private static var folder: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/Replies", isDirectory: true) }
    public static func file(_ token: String) -> URL { folder.appendingPathComponent("\(token).json") }
    public static func write(_ value: JSONValue, token: String) {
        // Any program can open a link of this app, so the name must be exactly what the server makes: a UUID.
        guard UUID(uuidString: token) != nil else { return }
        Log.attempt(.storage, "Answer the tool server") {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try value.serialized().write(to: file(token), atomically: true, encoding: .utf8)
        }
    }
}
