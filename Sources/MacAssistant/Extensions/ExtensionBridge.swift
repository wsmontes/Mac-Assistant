import AppKit
import AssistantCore
import WebKit

/// Everything a window may ask of the Mac. Each call is checked against the manifest the user approved.
@MainActor
final class ExtensionBridge: NSObject, WKScriptMessageHandlerWithReply {
    let extensionID: String
    let manifest: ExtensionManifest
    let store: ExtensionStore
    weak var controller: ExtensionWindowController?
    private var pickedFolders: [URL] = []

    private static let maxBytes = 5_000_000

    init(extensionID: String, manifest: ExtensionManifest, store: ExtensionStore) {
        self.extensionID = extensionID
        self.manifest = manifest
        self.store = store
    }

    struct Failure: Error { var message: String }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard let body = message.body as? [String: Any], let method = body["method"] as? String else { return (nil, "Malformed request.") }
        let args = (body["args"] as? [String: Any]) ?? [:]
        let converted = (try? JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: args))) ?? .null
        do {
            let result = try await handle(method, converted)
            return (result.foundationObject, nil)
        } catch let failure as Failure {
            return (nil, failure.message)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private func handle(_ method: String, _ args: JSONValue) async throws -> JSONValue {
        switch method {
        case "storage.get": return storage()[try string(args, "key")] ?? .null
        case "storage.set":
            var all = storage()
            all[try string(args, "key")] = args["value"] ?? .null
            try saveStorage(all)
            return .null
        case "storage.remove":
            var all = storage()
            all[try string(args, "key")] = nil
            try saveStorage(all)
            return .null
        case "storage.keys": return .array(storage().keys.sorted().map { .string($0) })

        case "fs.pickFolder":
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = String(localized: "Choose")
            panel.message = String(localized: "\(manifest.name) asks for a folder")
            guard panel.runModal() == .OK, let url = panel.url else { return .null }
            pickedFolders.append(url.resolvingSymlinksInPath().standardizedFileURL)
            return .string(url.path)
        case "fs.list":
            let url = try allowed(try string(args, "path"))
            let items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])
            return .array(items.prefix(2000).map { item in
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                return ["name": .string(item.lastPathComponent), "isDirectory": .bool(values?.isDirectory ?? false), "size": .number(Double(values?.fileSize ?? 0))]
            })
        case "fs.readText":
            let url = try allowed(try string(args, "path"))
            let data = try Data(contentsOf: url)
            guard data.count <= Self.maxBytes else { throw Failure(message: "The file is larger than 5 MB.") }
            return .string(String(decoding: data, as: UTF8.self))
        case "fs.writeText":
            let url = try allowed(try string(args, "path"))
            let text = try string(args, "text")
            guard text.utf8.count <= Self.maxBytes else { throw Failure(message: "The text is larger than 5 MB.") }
            try text.write(to: url, atomically: true, encoding: .utf8)
            return .null

        case "http.fetch": return try await fetch(args)

        case "tools.run":
            guard manifest.allPermissions.scripts else { throw Failure(message: "This extension did not declare permissions.scripts.") }
            return try await store.runTool(extension: extensionID, tool: try string(args, "name"), input: args["input"] ?? [:])

        case "notify":
            guard manifest.allPermissions.notifications else { throw Failure(message: "This extension did not declare permissions.notifications.") }
            Notifier.post(id: UUID(), heading: args["title"]?.string ?? manifest.name, body: args["body"]?.string ?? "")
            return .null

        case "window.setTitle":
            controller?.window.title = try string(args, "title")
            return .null
        case "window.close":
            controller?.window.close()
            return .null

        default:
            throw Failure(message: "Unknown call: \(method)")
        }
    }

    private func string(_ args: JSONValue, _ key: String) throws -> String {
        guard let value = args[key]?.string else { throw Failure(message: "Missing argument: \(key)") }
        return value
    }

    // MARK: Storage

    private var storageFile: URL { store.dataDirectory(for: extensionID).appendingPathComponent("storage.json") }

    private func storage() -> [String: JSONValue] {
        (try? JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: storageFile))) ?? [:]
    }

    private func saveStorage(_ values: [String: JSONValue]) throws {
        try FileManager.default.createDirectory(at: storageFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(values).write(to: storageFile, options: .atomic)
    }

    // MARK: Files

    /// A path is usable only inside a folder the user approved in the manifest or picked in this window.
    private func allowed(_ path: String) throws -> URL {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardizedFileURL
        let roots = manifest.allPermissions.folders.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardizedFileURL } + pickedFolders
        guard roots.contains(where: { url.path == $0.path || url.path.hasPrefix($0.path + "/") }) else {
            throw Failure(message: "Not allowed: \(path) is outside the folders this extension may use. Ask the user to pick one with assistant.fs.pickFolder().")
        }
        return url
    }

    // MARK: Network

    private func fetch(_ args: JSONValue) async throws -> JSONValue {
        guard let url = URL(string: try string(args, "url")) else { throw Failure(message: "Only https addresses can be fetched.") }
        var headers: [String: String] = [:]
        for (key, value) in args["headers"]?.object ?? [:] { if let string = value.string { headers[key] = string } }
        let body = args["body"]?.string.map { Data($0.utf8) }
        do {
            let response = try await ExtensionHTTPClient.fetch(
                url: url,
                method: args["method"]?.string?.uppercased() ?? "GET",
                headers: headers,
                body: body,
                allowedHosts: manifest.allPermissions.network,
                maxBytes: Self.maxBytes,
                timeout: 30
            )
            let responseHeaders: [String: JSONValue] = response.headers.mapValues { .string($0) }
            return ["status": .number(Double(response.status)), "headers": .object(responseHeaders),
                    "body": .string(String(decoding: response.body, as: UTF8.self))]
        } catch let error as ExtensionNetworkError {
            throw Failure(message: error.localizedDescription)
        } catch is CancellationError {
            throw Failure(message: "Request cancelled.")
        } catch {
            throw Failure(message: error.localizedDescription)
        }
    }
}

extension JSONValue {
    /// A value WebKit can hand to JavaScript.
    var foundationObject: Any {
        switch self {
        case .null: NSNull()
        case .bool(let b): b
        case .number(let n): n
        case .string(let s): s
        case .array(let a): a.map(\.foundationObject)
        case .object(let o): o.mapValues(\.foundationObject)
        }
    }
}
