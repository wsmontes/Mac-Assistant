import AppKit
import AssistantCore
import QuickLookThumbnailing
import UniformTypeIdentifiers
import WebKit

/// Draws materials: as a page to look at, as a picture, and as files of other kinds.
@MainActor
enum MaterialRenderer {
    /// Nothing in a material can reach the network or the disk.
    static let policy = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; connect-src 'none'; worker-src blob:; frame-src 'none'; form-action 'none'"

    /// Offline libraries injected into pages that use them: three.js (and its OrbitControls) and Plotly.
    private static var libraryCache: [String: String] = [:]

    private static func library(_ name: String) -> String {
        if let cached = libraryCache[name] { return cached }
        guard let url = Bundle.main.url(forResource: name, withExtension: "js"), let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        let safe = text.replacingOccurrences(of: "</script", with: "<\\/script")
        libraryCache[name] = safe
        return safe
    }

    /// The library scripts a page asks for, either in `<meta name="maviz-libs">` or by mentioning them.
    static func libraries(for html: String) -> String {
        var wanted: Set<String> = []
        if let regex = try? NSRegularExpression(pattern: "name=[\"']maviz-libs[\"'][^>]*content=[\"']([^\"']+)[\"']"),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let range = Range(match.range(at: 1), in: html) {
            for word in html[range].split(separator: " ") { wanted.insert(word.lowercased()) }
        }
        let low = html.lowercased()
        if html.contains("THREE") || low.contains("three.") || low.contains("maviz-three") { wanted.insert("three") }
        if html.contains("OrbitControls") { wanted.insert("orbit") }
        if html.contains("Plotly") || low.contains("maviz-plotly") { wanted.insert("plotly") }
        guard !wanted.isEmpty else { return "" }
        var scripts = ""
        if wanted.contains("three") { scripts += "<script data-ma=\"three\">\(library("lib-three.min"))</script>" }
        if wanted.contains("orbit") { scripts += "<script data-ma=\"orbit\">\(library("lib-orbit-controls"))</script>" }
        if wanted.contains("plotly") { scripts += "<script data-ma=\"plotly\">\(library("lib-plotly.min"))</script>" }
        return scripts
    }

    private static let paper = """
    :root { color-scheme: light dark; }
    body.ma-paper { font: 15px/1.62 -apple-system, system-ui; color: CanvasText; max-width: 720px; margin: 0 auto; padding: 44px 40px 72px; overflow-wrap: break-word; }
    .ma-paper h1 { font-size: 30px; line-height: 1.2; letter-spacing: -.02em; margin: 0 0 18px; } .ma-paper h2 { font-size: 21px; margin: 34px 0 10px; letter-spacing: -.01em; } .ma-paper h3 { font-size: 16px; margin: 24px 0 6px; }
    .ma-paper p, .ma-paper ul, .ma-paper ol { margin: 0 0 14px; } .ma-paper li { margin: 4px 0; } .ma-paper a { color: LinkText; }
    .ma-paper blockquote { margin: 0 0 14px; padding: 2px 0 2px 16px; border-left: 3px solid color-mix(in srgb, CanvasText 20%, transparent); opacity: .8; }
    .ma-paper code { font: 13px ui-monospace, monospace; background: color-mix(in srgb, CanvasText 7%, transparent); border-radius: 5px; padding: 1px 5px; } .ma-paper pre { background: color-mix(in srgb, CanvasText 6%, transparent); padding: 14px 16px; border-radius: 10px; overflow-x: auto; } .ma-paper pre code { background: none; padding: 0; }
    .ma-paper hr { border: 0; border-top: 1px solid color-mix(in srgb, CanvasText 15%, transparent); margin: 28px 0; } .ma-paper img { max-width: 100%; }
    .ma-paper .scroll { overflow-x: auto; margin: 0 0 18px; } .ma-paper table { border-collapse: collapse; width: 100%; font-size: 13.5px; }
    .ma-paper th { text-align: left; font-weight: 600; border-bottom: 1.5px solid color-mix(in srgb, CanvasText 30%, transparent); } .ma-paper th, .ma-paper td { padding: 8px 12px 8px 0; vertical-align: top; } .ma-paper td { border-bottom: 1px solid color-mix(in srgb, CanvasText 10%, transparent); } .ma-paper li.box { list-style: none; margin-left: -20px; } .ma-paper th.n, .ma-paper td.n { text-align: right; font-variant-numeric: tabular-nums; }
    body.ma-table { max-width: none; padding: 24px 28px 48px; } .ma-table th { position: sticky; top: 0; background: Canvas; }
    @media print { body.ma-paper { max-width: none; padding: 0; } .ma-table th { position: static; } tr, blockquote, pre { break-inside: avoid; } h1, h2, h3 { break-after: avoid; } }
    """

    enum Purpose { case look, export }

    /// The page shown for a material whose content is text.
    static func page(_ material: Material, _ data: Data, for purpose: Purpose = .look) -> String {
        let text = String(decoding: data, as: UTF8.self)
        let still = purpose == .export ? "*, *::before, *::after { animation-duration: 0s !important; animation-delay: 0s !important; transition: none !important; }" : "@media (prefers-reduced-motion: reduce) { * { animation: none !important; transition: none !important; } }"
        func head(_ style: String) -> String {
            "<meta data-ma charset=\"utf-8\"><meta data-ma http-equiv=\"Content-Security-Policy\" content=\"\(policy)\"><style data-ma>\(style)\(still)</style>" + libraries(for: text)
        }
        switch material.fileExtension {
        case "html", "htm":
            let style = ExtensionDocs.theme + "html, body { height: auto; }"
            let top = head(style)
            for mark in ["<head>", "<html>"] {
                if let range = text.range(of: mark, options: .caseInsensitive) { return text.replacingCharacters(in: range, with: text[range] + top) }
            }
            if let range = text.range(of: "<(head|html)\\s[^>]*>", options: [.regularExpression, .caseInsensitive]) { return text.replacingCharacters(in: range, with: text[range] + top) }
            if text.range(of: "<body", options: .caseInsensitive) != nil { return "<!doctype html>" + top + text }
            return "<!doctype html><html><head>\(top)</head><body style=\"padding:28px 24px\">\(text)</body></html>"
        case "csv", "tsv":
            let rows = MaterialFormats.rows(text, separator: MaterialFormats.separator(of: text, fileExtension: material.fileExtension))
            return "<!doctype html><html><head>\(head(paper))</head><body class=\"ma-paper ma-table\">\(MaterialFormats.tableHTML(Array(rows.prefix(5000))))</body></html>"
        case "svg":
            return "<!doctype html><html><head>\(head("body{margin:0;display:grid;place-items:center;min-height:100vh} svg{max-width:100vw;height:auto}"))</head><body>\(text)</body></html>"
        case "md", "markdown":
            return "<!doctype html><html><head>\(head(paper))</head><body class=\"ma-paper\">\(MaterialFormats.markdownHTML(text))</body></html>"
        default:
            return "<!doctype html><html><head>\(head(paper))</head><body class=\"ma-paper\"><pre style=\"white-space:pre-wrap;background:none;padding:0\">\(MaterialFormats.escape(text))</pre></body></html>"
        }
    }

    // MARK: Formats

    enum Format: String, CaseIterable {
        case pdf, png, docx, xlsx, csv, html, md, txt
        var label: String {
            switch self {
            case .pdf: "PDF"
            case .png: String(localized: "Image (PNG)")
            case .docx: "Word"
            case .xlsx: "Excel"
            case .csv: "CSV"
            case .html: String(localized: "Web page (HTML)")
            case .md: "Markdown"
            case .txt: String(localized: "Plain text")
            }
        }
    }

    static func formats(for material: Material) -> [Format] {
        switch material.fileExtension {
        case "html", "htm": [.pdf, .png, .docx, .xlsx, .html, .txt]
        case "md", "markdown", "txt": [.pdf, .png, .docx, .html, .md, .txt]
        case "csv", "tsv": [.xlsx, .csv, .pdf, .png, .docx, .html]
        case "svg": [.pdf, .png]
        case "png", "jpg", "jpeg", "gif", "webp", "heic": [.pdf, .png]
        default: []
        }
    }

    static func export(_ material: Material, as format: Format) async throws -> Data {
        guard let store = Mind.shared.materials else { throw MaterialError(String(localized: "The Materials library could not be opened.")) }
        guard formats(for: material).contains(format) else { throw MaterialError("\(material.title) (.\(material.fileExtension)) cannot become \(format.rawValue). It can become: \(formats(for: material).map(\.rawValue).joined(separator: ", ")).") }
        let data = try store.data(material)
        if material.kind == .image, material.fileExtension != "svg" { return try image(data, as: format) }
        let text = String(decoding: data, as: UTF8.self)
        switch format {
        case .md: return data
        case .csv:
            return data
        case .txt: return Data(store.plainText(material).utf8)
        case .html: return Data(page(material, data).utf8)
        case .xlsx:
            if ["csv", "tsv"].contains(material.fileExtension) { return try MaterialFormats.spreadsheet(MaterialFormats.rows(text, separator: MaterialFormats.separator(of: text, fileExtension: material.fileExtension))) }
            let rows = try await Press(material, data).tables()
            guard !rows.isEmpty else { throw MaterialError(String(localized: "This page has no table to put in a spreadsheet.")) }
            return try MaterialFormats.spreadsheet(rows)
        case .docx:
            let rich = try richText(material, data)
            return try rich.data(from: NSRange(location: 0, length: rich.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML, .title: material.title])
        case .pdf:
            let press = Press(material, data)
            // A designed page stays in one piece; a text goes on sheets of paper.
            return try await material.kind == .page || material.fileExtension == "svg" ? press.onePagePDF() : press.sheets()
        case .png:
            guard let picture = try await Press(material, data).picture().png else { throw MaterialError(String(localized: "The picture could not be made.")) }
            return picture
        }
    }

    private static func image(_ data: Data, as format: Format) throws -> Data {
        guard let image = NSImage(data: data) else { throw MaterialError(String(localized: "The picture could not be read.")) }
        if format == .png, let png = image.png { return png }
        let view = NSImageView(image: image)
        view.frame = NSRect(origin: .zero, size: image.size)
        return view.dataWithPDF(inside: view.bounds)
    }

    /// For Word and for copying. The importer would fetch pictures from the network, so anything that points there is taken out first.
    static func richText(_ material: Material, _ data: Data) throws -> NSAttributedString {
        var html = String(decoding: data, as: UTF8.self)
        if !["html", "htm"].contains(material.fileExtension) { html = page(material, data, for: .export) }
        html = html.replacingOccurrences(of: "(?is)<(script|iframe|object|video|audio|svg|canvas)\\b.*?</\\1>|<(link|meta|base|embed|img|source)\\b[^>]*>|<style\\b.*?</style>", with: "", options: .regularExpression)
        html = html.replacingOccurrences(of: "(?i)url\\s*\\([^)]*\\)|\\sstyle\\s*=\\s*(\"[^\"]*\"|'[^']*')|\\sbackground\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)", with: "", options: .regularExpression)
        html = "<meta charset=\"utf-8\"><style>body{font-family:'Helvetica Neue';font-size:12pt;color:#000} h1{font-size:22pt} h2{font-size:16pt} h3{font-size:13pt} table{border-collapse:collapse} td,th{border:1px solid #bbb;padding:4px 8px} th{font-weight:bold}</style>" + html
        guard let rich = NSAttributedString(html: Data(html.utf8), options: [.characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil), rich.length > 0 else {
            throw MaterialError(String(localized: "The text could not be converted."))
        }
        return rich
    }

    // MARK: Copying

    static func copy(_ material: Material, asPicture: Bool = false) async throws {
        guard let store = Mind.shared.materials else { return }
        let data = try store.data(material)
        let board = NSPasteboard.general
        if material.kind == .image && material.fileExtension != "svg" || asPicture || material.kind == .page || material.fileExtension == "svg" {
            let png = try await export(material, as: .png)
            board.clearContents()
            let item = NSPasteboardItem()
            item.setData(png, forType: .png)
            // A page is also words, for places that take only those.
            if !asPicture, material.kind == .page { item.setString(store.plainText(material), forType: .string) }
            board.writeObjects([item])
            return
        }
        guard material.isText else { board.clearContents(); board.writeObjects([material.file as NSURL]); return }
        let text = String(decoding: data, as: UTF8.self)
        board.clearContents()
        let item = NSPasteboardItem()
        if material.kind == .table {
            // Spreadsheets paste tabs into cells.
            let rows = MaterialFormats.rows(text, separator: MaterialFormats.separator(of: text, fileExtension: material.fileExtension))
            item.setString(rows.map { $0.map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\t") }.joined(separator: "\n"), forType: .string)
        } else { item.setString(text, forType: .string) }
        if material.fileExtension != "txt", let rich = try? richText(material, data), let rtf = rich.rtf(from: NSRange(location: 0, length: rich.length), documentAttributes: [:]) { item.setData(rtf, forType: .rtf) }
        board.writeObjects([item])
    }
}

extension NSImage {
    var png: Data? { tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?.representation(using: .png, properties: [:]) }
}

/// A web view nobody sees, for making pictures and PDFs.
@MainActor
final class Press: NSObject, WKNavigationDelegate {
    private let web: WKWebView
    private let window: NSWindow
    private let html: String
    private let width: CGFloat
    private var loaded: CheckedContinuation<Void, Error>?
    private var limit: Task<Void, Never>?

    init(_ material: Material, _ data: Data, width: CGFloat? = nil) {
        html = MaterialRenderer.page(material, data, for: .export)
        self.width = width ?? CGFloat(min(max(material.width ?? (material.kind == .table ? 1000 : 820), 320), 1600))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let frame = NSRect(x: 0, y: 0, width: self.width, height: 800)
        web = WKWebView(frame: frame, configuration: config)
        // Off every screen. Without a window some pages are never drawn.
        window = NSWindow(contentRect: frame.offsetBy(dx: -20_000, dy: -20_000), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        // Paper is white whatever the Mac looks like.
        window.appearance = NSAppearance(named: .aqua)
        super.init()
        web.navigationDelegate = self
    }

    private func load() async throws {
        window.orderBack(nil)
        try await withCheckedThrowingContinuation { continuation in
            loaded = continuation
            web.loadHTMLString(html, baseURL: nil)
            limit = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
                self?.finish(MaterialError(String(localized: "The page took too long to draw.")))
            }
        }
        // Scripts that draw need a moment; Plotly and WebGL scenes take a little longer.
        let wait: UInt64 = html.contains("Plotly") || html.contains("THREE") ? 2_200_000_000 : (html.contains("<script") ? 900_000_000 : 150_000_000)
        try await Task.sleep(nanoseconds: wait)
    }

    private func finish(_ error: Error?) {
        guard let continuation = loaded else { return }
        loaded = nil
        limit?.cancel()
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish(error) }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy { action.request.url?.scheme == "about" ? .allow : .cancel }

    /// Makes the page exactly as tall as its content.
    private func fit() async throws {
        let height = try await web.evaluateJavaScript("(()=>{const b=document.body,r=document.documentElement;if(!b)return 0;return r.scrollHeight>innerHeight?r.scrollHeight:Math.ceil(b.getBoundingClientRect().bottom+parseFloat(getComputedStyle(b).marginBottom))})()") as? Double ?? 800
        let size = NSSize(width: width, height: min(max(height, 120), 14_000))
        window.setContentSize(size)
        web.frame = NSRect(origin: .zero, size: size)
        try await Task.sleep(nanoseconds: 250_000_000)
    }

    func picture() async throws -> NSImage {
        defer { window.orderOut(nil) }
        try await load(); try await fit()
        let config = WKSnapshotConfiguration()
        config.rect = web.bounds
        return try await web.takeSnapshot(configuration: config)
    }

    /// The top of the page, for a thumbnail.
    func cover(height: CGFloat) async throws -> NSImage {
        defer { window.orderOut(nil) }
        try await load()
        window.setContentSize(NSSize(width: width, height: height))
        web.frame = NSRect(x: 0, y: 0, width: width, height: height)
        try await Task.sleep(nanoseconds: 150_000_000)
        let config = WKSnapshotConfiguration()
        config.rect = web.bounds
        config.snapshotWidth = 480
        return try await web.takeSnapshot(configuration: config)
    }

    func onePagePDF() async throws -> Data {
        defer { window.orderOut(nil) }
        try await load(); try await fit()
        let config = WKPDFConfiguration()
        config.rect = web.bounds
        return try await web.pdf(configuration: config)
    }

    func sheets() async throws -> Data {
        defer { window.orderOut(nil) }
        try await load()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        let info = NSPrintInfo()
        info.paperSize = Locale.current.measurementSystem == .us ? NSSize(width: 612, height: 792) : NSSize(width: 595, height: 842)
        (info.topMargin, info.bottomMargin, info.leftMargin, info.rightMargin) = (54, 54, 54, 54)
        (info.horizontalPagination, info.verticalPagination) = (.fit, .automatic)
        (info.isHorizontallyCentered, info.isVerticallyCentered) = (false, false)
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        let operation = web.printOperation(with: info)
        (operation.showsPrintPanel, operation.showsProgressPanel) = (false, false)
        operation.view?.frame = web.bounds
        // The web view draws its sheets in another process, so waiting here in place would stop it.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            printed = continuation
            operation.runModal(for: window, delegate: self, didRun: #selector(didPrint(_:success:context:)), contextInfo: nil)
        }
        let data = try Data(contentsOf: file)
        guard data.count > 500 else { throw MaterialError(String(localized: "The PDF could not be made.")) }
        return data
    }
    private var printed: CheckedContinuation<Void, Never>?
    @objc private func didPrint(_ operation: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) { printed?.resume(); printed = nil }

    /// Every table of the page, one after the other.
    func tables() async throws -> [[String]] {
        defer { window.orderOut(nil) }
        try await load()
        let found = try await web.evaluateJavaScript("[...document.querySelectorAll('table')].flatMap((t,i)=>(i?[['']]:[]).concat([...t.rows].map(r=>[...r.cells].map(c=>c.innerText.trim()))))")
        return (found as? [[String]]) ?? []
    }
}

/// Small pictures of materials, made once per version and kept.
@MainActor @Observable
final class Thumbnails {
    static let shared = Thumbnails()
    private var images: [String: NSImage] = [:]
    @ObservationIgnored private var busy: Set<String> = []
    @ObservationIgnored private var line: Task<Void, Never>?

    private func key(_ material: Material) -> String { "\(material.id)-\(material.version)" }

    func image(for material: Material) -> NSImage? {
        let key = key(material)
        if let image = images[key] { return image }
        if busy.insert(key).inserted { Task { await make(material, key: key) } }
        return nil
    }

    private func make(_ material: Material, key: String) async {
        guard let store = Mind.shared.materials else { return }
        let file = store.support.appendingPathComponent("Thumbnails/\(key).png")
        if let image = NSImage(contentsOf: file) { images[key] = image; return }
        // One at a time: each needs a web view.
        let before = line
        let work = Task {
            await before?.value
            var image: NSImage?
            if material.isText, let data = try? store.data(material) {
                let width = CGFloat(material.width ?? 720)
                image = try? await Press(material, data, width: width).cover(height: width * 0.72)
            } else {
                let request = QLThumbnailGenerator.Request(fileAt: material.file, size: CGSize(width: 480, height: 346), scale: 2, representationTypes: .thumbnail)
                image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
            }
            guard let image else { return }
            images[key] = image
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? image.png?.write(to: file)
        }
        line = work
        await work.value
    }
}
