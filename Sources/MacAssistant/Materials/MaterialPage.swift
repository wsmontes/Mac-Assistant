import AppKit
import AssistantCore
import QuickLookUI
import SwiftUI
import WebKit

/// One material, whole, with everything that can be done with it. Used in the main window and in a window of its own.
struct MaterialPage: View {
    let id: String
    private let mind = Mind.shared
    @State private var version: Int?
    @State private var editing = false
    @State private var draft = ""
    @State private var editor = PageEditor()
    @State private var wish = ""
    @State private var task: Int?
    @State private var copied = false
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var loaded: (key: String, data: Data)?

    private var material: Material? { mind.material(id) }
    private var working: VoiceTask? { task.flatMap { AppModel.companion.tasks.task($0) } }

    var body: some View {
        if let material {
            VStack(spacing: 0) {
                if let version, version != material.version { olderBar(material, version) }
                content(material)
                changeBar(material)
            }
            .navigationTitle(material.title)
            .navigationSubtitle(String(localized: "Version \(version ?? material.version) · \(shownDate(material).formatted(.relative(presentation: .named)))"))
            .toolbar { toolbar(material) }
            .alert("Rename", isPresented: $renaming) {
                TextField("Title", text: $newTitle)
                Button("Rename") { do { try mind.materials?.rename(id, to: newTitle); mind.refresh() } catch { MaterialActions.problem(error) } }
                Button("Cancel", role: .cancel) {}
            }
            .task(id: "\(material.version)-\(version ?? 0)") { load(material) }
        } else {
            ContentUnavailableView("This material is gone", systemImage: "doc.questionmark", description: Text("It may be in the Trash."))
        }
    }

    private func shownDate(_ material: Material) -> Date {
        guard let version, version != material.version else { return material.updated }
        return mind.materials?.versions(of: id).first { $0.number == version }?.date ?? material.updated
    }

    private func load(_ material: Material) {
        guard let store = mind.materials else { return }
        do { loaded = ("\(material.id)-\(version ?? material.version)", try store.data(material, version: version)) } catch { loaded = nil }
    }

    @ViewBuilder private func content(_ material: Material) -> some View {
        if editing, material.kind != .page {
            TextEditor(text: $draft).font(.system(size: 13, design: material.kind == .table ? .monospaced : .default)).scrollContentBackground(.hidden).padding(16).background(.background)
        } else if material.isText {
            if let loaded {
                MaterialWebView(html: MaterialRenderer.page(material, loaded.data), key: loaded.key + (editing ? "-edit" : ""), editing: editing, editor: editor, designWidth: material.kind == .page ? material.width : nil)
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        } else {
            QuickLook(file: version.flatMap { v in mind.materials?.versions(of: id).first { $0.number == v }?.file } ?? material.file)
        }
    }

    // MARK: Bars

    private func olderBar(_ material: Material, _ number: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.orange)
            Text("You are looking at version \(number) of \(material.version).").font(.callout)
            Spacer()
            Button("Use This Version") {
                do { try mind.materials?.restore(id, version: number); version = nil; mind.refresh() } catch { MaterialActions.problem(error) }
            }
            Button("Back to the Latest") { version = nil }
        }
        .controlSize(.small).padding(.horizontal, 16).padding(.vertical, 8).background(.orange.opacity(0.09))
    }

    /// Says what to change in plain words. The work happens in the background and the page refreshes by itself.
    private func changeBar(_ material: Material) -> some View {
        HStack(spacing: 10) {
            if editing {
                Text("Edit the text directly, then save. The earlier version is kept.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { editing = false }
                Button("Save") { save(material) }.buttonStyle(.borderedProminent).keyboardShortcut("s")
            } else if let working, working.isActive || !working.session.pendingApprovals.isEmpty {
                ProgressView().controlSize(.small)
                Text(working.line).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Show") { AppModel.show(.task(working.number)) }
                Button("Stop") { working.stop() }
            } else {
                Image(systemName: "sparkle").foregroundStyle(.tint)
                TextField("Ask for a change, for example “add a chart by year”…", text: $wish).textFieldStyle(.plain).onSubmit { ask(material) }
                Button { ask(material) } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .buttonStyle(.borderless).disabled(wish.trimmingCharacters(in: .whitespaces).isEmpty).accessibilityLabel("Send")
            }
        }
        .controlSize(.small).padding(.horizontal, 16).padding(.vertical, 10).background(.bar).overlay(alignment: .top) { Divider() }
    }

    private func ask(_ material: Material) {
        let text = wish.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        version = nil
        task = MaterialActions.change(material, text)
        if task != nil { wish = "" }
    }

    // MARK: Editing by hand

    /// A page with its own scripts changes itself while it is shown, so saving what is on screen would damage it.
    private func canEdit(_ material: Material) -> Bool {
        guard material.isText, material.fileExtension != "svg", version == nil else { return false }
        return material.kind != .page || !(loaded.map { String(decoding: $0.data, as: UTF8.self) } ?? "<script").localizedCaseInsensitiveContains("<script")
    }

    private func beginEditing() {
        guard let loaded else { return }
        draft = String(decoding: loaded.data, as: UTF8.self)
        editing = true
    }

    private func save(_ material: Material) {
        Task {
            do {
                let text = material.kind == .page ? try await editor.source(wasWhole: draft.range(of: "<(html|body|head)\\b", options: [.regularExpression, .caseInsensitive]) != nil) : draft
                guard !text.isEmpty else { throw MaterialError(String(localized: "The text is empty.")) }
                try mind.materials?.update(id, data: Data(text.utf8), note: String(localized: "Edited by you"))
                mind.refresh()
                editing = false
            } catch { MaterialActions.problem(error) }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private func toolbar(_ material: Material) -> some ToolbarContent {
        ToolbarItemGroup {
            if canEdit(material), !editing { Button { beginEditing() } label: { Label("Edit", systemImage: "pencil") }.help("Edit the text by hand") }
            Button { copy(material) } label: { Label("Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
                .help(material.kind == .page ? String(localized: "Copy as a picture and as text") : String(localized: "Copy"))
            if !MaterialRenderer.formats(for: material).isEmpty {
                Menu { ExportButtons(material: material) } label: { Label("Export", systemImage: "square.and.arrow.down") }.help("Save as another kind of file")
            }
            ShareLink(item: material.file).help("Send it with another app")
            Menu { MaterialMenu(material: material, version: $version, rename: { newTitle = material.title; renaming = true }) } label: { Label("More", systemImage: "ellipsis.circle") }
        }
    }

    private func copy(_ material: Material) {
        MaterialActions.copy(material) {
            copied = true
            Task { try? await Task.sleep(nanoseconds: 1_500_000_000); copied = false }
        }
    }
}

struct ExportButtons: View {
    let material: Material
    var body: some View { ForEach(MaterialRenderer.formats(for: material), id: \.self) { format in Button(format.label) { MaterialActions.export(material, as: format) } } }
}

private struct MaterialMenu: View {
    let material: Material
    @Binding var version: Int?
    let rename: () -> Void

    var body: some View {
        let versions = Mind.shared.materials?.versions(of: material.id) ?? []
        Button("Open in Its Own Window") { MaterialWindows.shared.show(material.id) }
        Button("Print…") { MaterialActions.print(material) }
        if material.isText { Button("Copy as a Picture") { MaterialActions.copy(material, asPicture: true) } }
        Divider()
        if versions.count > 1 {
            Menu("Versions") {
                ForEach(versions) { item in
                    Button { version = item.number == material.version ? nil : item.number } label: {
                        let name = "\(item.number) · \(item.date.formatted(date: .abbreviated, time: .shortened))" + (item.note.isEmpty ? "" : " · \(item.note)")
                        if item.number == version ?? material.version { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                }
            }
        }
        Menu("Keep It Updated") {
            Button("Every day at 8") { MaterialActions.keepUpdated(material, schedule: .daily(hour: 8, minute: 0, weekdays: nil)) }
            Button("Every Monday at 8") { MaterialActions.keepUpdated(material, schedule: .daily(hour: 8, minute: 0, weekdays: [2])) }
        }
        Divider()
        Button("Rename…", action: rename)
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([material.file]) }
        Button("Open with Another App") { NSWorkspace.shared.open(material.file) }
        Divider()
        Button("Move to Trash…", role: .destructive) { MaterialActions.remove([material]) }
    }
}

// MARK: - Showing

/// Reads back a page the user edited in place.
@MainActor
final class PageEditor {
    weak var web: WKWebView?

    func source(wasWhole: Bool) async throws -> String {
        guard let web else { throw MaterialError(String(localized: "The page is not ready.")) }
        // What the app added to show it does not belong in the file.
        let script = """
        (() => { const d = document.documentElement.cloneNode(true); d.querySelectorAll('[data-ma]').forEach(e => e.remove());
          d.querySelectorAll('[contenteditable]').forEach(e => e.removeAttribute('contenteditable'));
          return \(wasWhole) ? '<!doctype html>\\n' + d.outerHTML : d.querySelector('body').innerHTML; })()
        """
        return try await web.evaluateJavaScript(script) as? String ?? ""
    }
}

struct MaterialWebView: NSViewRepresentable {
    let html: String
    let key: String
    var editing = false
    var editor: PageEditor?
    /// A page made for a certain width shrinks whole in a narrower place, instead of breaking its lines.
    var designWidth: Int?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = FittingWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.underPageBackgroundColor = .textBackgroundColor
        web.allowsMagnification = true
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        editor?.web = web
        (web as? FittingWebView)?.designWidth = designWidth.map { CGFloat($0) }
        context.coordinator.editing = editing
        guard context.coordinator.key != key else { return }
        context.coordinator.key = key
        web.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var key = ""
        var editing = false

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if editing { webView.evaluateJavaScript("document.body.setAttribute('contenteditable','true'); document.body.style.outline='none'; document.body.focus()") }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if action.navigationType != .linkActivated { return url.scheme == "about" ? .allow : .cancel }
            if url.scheme == "macassistant-say" {
                let text = String(url.absoluteString.dropFirst("macassistant-say:".count)).removingPercentEncoding ?? ""
                if !text.isEmpty { StageController.shared.onSay?(text) }
            } else if ["http", "https", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
            else if url.scheme == "about", url.fragment != nil { return .allow }
            return .cancel
        }
    }
}

private final class FittingWebView: WKWebView {
    var designWidth: CGFloat? { didSet { fit() } }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); fit() }
    private func fit() {
        guard let designWidth, designWidth > 0, frame.width > 0 else { return }
        let zoom = min(1, max(0.4, frame.width / designWidth))
        if abs(zoom - pageZoom) > 0.005 { pageZoom = zoom }
    }
}

private struct QuickLook: NSViewRepresentable {
    let file: URL
    func makeNSView(context: Context) -> QLPreviewView { QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView() }
    func updateNSView(_ view: QLPreviewView, context: Context) { if (view.previewItem as? NSURL) as URL? != file { view.previewItem = file as NSURL } }
}

// MARK: - Windows

/// Ordinary windows for materials: they stay, move, resize and have every action in the title bar.
@MainActor
final class MaterialWindows: NSObject, NSWindowDelegate {
    static let shared = MaterialWindows()
    private var open: [String: NSWindow] = [:]

    @discardableResult
    func show(_ id: String, like scene: StageScene? = nil) -> Bool {
        guard let material = Mind.shared.material(id) else { return false }
        let window: NSWindow
        if let existing = open[id] { window = existing } else {
            let host = NSHostingController(rootView: MaterialPage(id: id).frame(minWidth: 420, minHeight: 320))
            host.sizingOptions = []
            window = NSWindow(contentViewController: host)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.title = material.title
            window.delegate = self
            let room = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame.size
            // Room for the title bar and the bar at the bottom.
            let width = CGFloat(material.width ?? (material.kind == .table ? 960 : 820)), height = CGFloat(material.height ?? 780) + 100
            window.setContentSize(NSSize(width: min(max(width, 560), room.width * 0.92), height: min(max(height, 420), room.height * 0.92)))
            window.center()
            if let last = open.values.first(where: \.isVisible) { window.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 28, y: last.frame.maxY - 28)) }
            open[id] = window
        }
        if let scene {
            // The assistant is showing it: put it in front without taking the keyboard from whatever the user is doing.
            window.orderFrontRegardless()
            StageController.shared.announce(scene)
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    func close(_ id: String) { open[id]?.close() }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        // Let the page go, so a game or an animation does not keep running unseen.
        for (id, other) in open where other === window { open[id] = nil }
        window.contentViewController = nil
    }
}
