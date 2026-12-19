import AppKit
import AssistantCore
import WebKit

/// Floating glass panels where the assistant shows what it designed. One scene at a time; a new one replaces the old.
@MainActor
final class StageController: NSObject, WKNavigationDelegate {
    static let shared = StageController()
    /// Text the user picked inside a scene, sent back to the assistant.
    var onSay: ((String) -> Void)?
    var speak: ((String) -> Void)?

    private var panel: NSPanel?
    private var webView: WKWebView?
    private var dismissTask: Task<Void, Never>?

    /// Scenes cannot reach the network or the disk: everything comes inline in the HTML.
    static let policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; connect-src 'none'; frame-src 'none'; form-action 'none'"

    func show(_ scene: StageScene) {
        dismissTask?.cancel()
        let size = sizeFor(scene)
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.title = scene.title
        panel.setContentSize(size)
        panel.setFrameOrigin(origin(for: scene, size: size, panel: panel))
        webView?.loadHTMLString(Self.document(for: scene), baseURL: nil)

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.makeKey()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        announce(scene)
        if scene.seconds > 0 {
            dismissTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(scene.seconds) * 1_000_000_000)
                if !Task.isCancelled { self?.dismiss() }
            }
        }
        NSAccessibility.post(element: panel, notification: .announcementRequested,
                             userInfo: [.announcement: scene.title, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// The sound, the tap and the words that go with something shown.
    func announce(_ scene: StageScene) {
        if scene.haptic { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
        if let sound = scene.sound { NSSound(named: NSSound.Name(sound))?.play() }
        if let narration = scene.narration, !narration.isEmpty { speak?(narration) }
    }

    func dismiss() {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            panel.animator().alphaValue = 0
        }, completionHandler: { panel.orderOut(nil) })
    }

    private func sizeFor(_ scene: StageScene) -> NSSize {
        if scene.placement == .fullscreen, let screen = NSScreen.main { return screen.visibleFrame.size }
        return NSSize(width: scene.width, height: scene.height)
    }

    private func origin(for scene: StageScene, size: NSSize, panel: NSPanel) -> NSPoint {
        let frame = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let full = panel.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
        switch scene.placement {
        case .center: return NSPoint(x: frame.midX - full.width / 2, y: frame.midY - full.height / 2)
        case .corner: return NSPoint(x: frame.maxX - full.width - 16, y: frame.maxY - full.height - 16)
        case .top: return NSPoint(x: frame.midX - full.width / 2, y: frame.maxY - full.height - 12)
        case .fullscreen: return frame.origin
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 16

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = self
        web.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: blur.leadingAnchor), web.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            web.topAnchor.constraint(equalTo: blur.topAnchor), web.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
        ])
        panel.contentView = blur
        webView = web
        return panel
    }

    static func document(for scene: StageScene) -> String {
        let style = ExtensionDocs.theme + """
        html, body { background: transparent !important; }
        body { padding: 28px 22px 22px; animation: stage-in .35s ease-out; }
        @keyframes stage-in { from { opacity: 0; transform: translateY(6px) scale(.985); } to { opacity: 1; transform: none; } }
        @media (prefers-reduced-motion: reduce) { * { animation: none !important; transition: none !important; } }
        """
        let head = "<meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\"><style>\(style)</style>"
        let html = scene.html
        if html.range(of: "<head>", options: .caseInsensitive) != nil {
            return html.replacingOccurrences(of: "<head>", with: "<head>" + head, options: .caseInsensitive)
        }
        return "<!doctype html><html><head>\(head)<title>\(scene.title)</title></head><body>\(html)</body></html>"
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if url.scheme == "about" || (url.scheme == nil && action.navigationType == .other) { return .allow }
        if url.scheme == "macassistant-say" {
            let text = String(url.absoluteString.dropFirst("macassistant-say:".count)).removingPercentEncoding ?? ""
            if !text.isEmpty { onSay?(text) }
            return .cancel
        }
        if action.navigationType == .linkActivated, ["http", "https", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        return action.navigationType == .other && url.absoluteString == "about:blank" ? .allow : .cancel
    }
}
