import AppKit
import AssistantCore
import UniformTypeIdentifiers
import WebKit

let extensionScheme = "macassistant-ext"

/// Serves an extension's files to its own web view, and the shared theme to all of them.
final class ExtensionSchemeHandler: NSObject, WKURLSchemeHandler {
    let extensionID: String
    let store: ExtensionStore

    init(extensionID: String, store: ExtensionStore) {
        self.extensionID = extensionID
        self.store = store
    }

    /// No network, no frames, nothing from outside the extension.
    static let policy = "default-src macassistant-ext:; script-src macassistant-ext: 'unsafe-inline'; style-src macassistant-ext: 'unsafe-inline'; img-src macassistant-ext: data: blob:; media-src macassistant-ext: data: blob:; font-src macassistant-ext: data:; connect-src macassistant-ext:; frame-src 'none'; form-action 'none'; object-src 'none'"

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let host = url.host else { return fail(task, 400) }
        var data: Data?
        var mime = "application/octet-stream"

        if host == "_system" {
            if url.path == "/theme.css" { data = Data(ExtensionDocs.theme.utf8); mime = "text/css" }
        } else if host == extensionID {
            let base = store.root.appendingPathComponent(extensionID, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            let file = base.appendingPathComponent(String(url.path.dropFirst())).resolvingSymlinksInPath().standardizedFileURL
            if file.path.hasPrefix(base.path + "/"), let contents = try? Data(contentsOf: file) {
                data = contents
                mime = Self.mimeType(for: file)
            }
        }

        guard let data else { return fail(task, 404) }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": mime, "Content-Length": String(data.count),
            "Content-Security-Policy": Self.policy, "Cache-Control": "no-store",
        ])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    private func fail(_ task: any WKURLSchemeTask, _ status: Int) {
        let response = HTTPURLResponse(url: task.request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
        task.didReceive(response)
        task.didReceive(Data("Not found".utf8))
        task.didFinish()
    }

    static func mimeType(for file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "html", "htm": "text/html; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "json": "application/json; charset=utf-8"
        case "svg": "image/svg+xml"
        default: UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
    }
}

@MainActor
final class ExtensionWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate {
    let extensionID: String
    let windowID: String
    let window: NSWindow
    let webView: WKWebView
    let bridge: ExtensionBridge
    var onClose: ((ExtensionWindowController) -> Void)?
    private let entryURL: URL

    static let bridgeScript = #"""
    (function () {
      const handler = window.webkit.messageHandlers.assistant;
      const call = (method, args) => handler.postMessage({ method, args: args || {} })
        .catch(e => { throw new Error(e && e.message ? e.message : String(e)); });
      window.assistant = Object.freeze({
        version: 1,
        storage: {
          get: key => call('storage.get', { key }), set: (key, value) => call('storage.set', { key, value }),
          remove: key => call('storage.remove', { key }), keys: () => call('storage.keys'),
        },
        fs: {
          pickFolder: () => call('fs.pickFolder'), list: path => call('fs.list', { path }),
          readText: path => call('fs.readText', { path }), writeText: (path, text) => call('fs.writeText', { path, text }),
        },
        http: { fetch: (url, init) => call('http.fetch', Object.assign({ url }, init || {})) },
        tools: { run: (name, input) => call('tools.run', { name, input: input === undefined ? {} : input }) },
        notify: (title, body) => call('notify', { title, body }),
        window: { setTitle: title => call('window.setTitle', { title }), close: () => call('window.close') },
      });
    })();
    """#

    init(host: ExtensionHost, info: ExtensionInfo, spec: ExtensionWindow) {
        extensionID = info.id
        windowID = spec.id
        let manifest = info.manifest!

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(ExtensionSchemeHandler(extensionID: info.id, store: host.store), forURLScheme: extensionScheme)
        config.userContentController.addUserScript(WKUserScript(source: Self.bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        bridge = ExtensionBridge(extensionID: info.id, manifest: manifest, store: host.store)
        config.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: "assistant")

        webView = WKWebView(frame: .zero, configuration: config)
        webView.isInspectable = true
        webView.underPageBackgroundColor = .windowBackgroundColor
        entryURL = URL(string: "\(extensionScheme)://\(info.id)/\(spec.entry)")!

        let size = NSSize(width: spec.width ?? 640, height: spec.height ?? 480)
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if spec.resizable ?? true { style.insert(.resizable) }
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        window.title = spec.title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentView = webView
        window.contentMinSize = NSSize(width: 240, height: 160)
        window.center()

        super.init()
        window.delegate = self
        webView.navigationDelegate = self
        bridge.controller = self
        webView.load(URLRequest(url: entryURL))
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func reload() {
        webView.load(URLRequest(url: entryURL))
    }

    /// A picture for the list of apps, once the window has had time to draw itself.
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await self?.takePicture()
        }
    }

    private func takePicture() async {
        guard window.isVisible else { return }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 640
        if let image = try? await webView.takeSnapshot(configuration: config) { AppPictures.shared.keep(image, for: extensionID) }
    }

    func windowWillClose(_ notification: Notification) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "assistant", contentWorld: .page)
        webView.navigationDelegate = nil
        onClose?(self)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if url.scheme == extensionScheme || url.scheme == "about" { return .allow }
        if action.navigationType == .linkActivated, ["http", "https", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        return .cancel
    }
}
