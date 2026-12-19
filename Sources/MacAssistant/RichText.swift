import AppKit
import AssistantCore
import SwiftUI

/// Notion-like renderer for Markdown answers: real headings, paragraphs, lists, tables, code blocks and quotes
/// instead of one run of inline text with visible pipes and hashes.
struct RichTextView: View {
    let text: String
    var font: Font = .body
    var color: Color = .primary

    var body: some View {
        RichBlockList(blocks: MarkdownParser.parse(text), font: font, color: color)
    }
}

private struct RichBlockList: View {
    let blocks: [MarkdownBlock]
    var font: Font = .body
    var color: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                blockView(block, first: index == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock, first: Bool) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(inlineMarkdown(text))
                .font(headingFont(level))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, first ? 0 : (level <= 2 ? 6 : 2))
        case .paragraph(let text):
            Text(inlineMarkdown(text))
                .font(font)
                .foregroundStyle(color)
                .lineSpacing(3.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .list(let items):
            MarkdownListView(items: items, font: font, color: color)
        case .table(let table):
            MarkdownTableView(table: table)
        case .code(let language, let text):
            if let spec = LiveMaterialSpec(language: language, text: text) {
                LiveMaterialBlock(spec: spec)
            } else {
                MarkdownCodeView(language: language, text: text)
            }
        case .quote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.accentColor.opacity(0.35))
                    .frame(width: 3)
                RichBlockList(blocks: inner, font: font, color: .secondary)
            }
        case .divider:
            Rectangle()
                .fill(Color.primary.opacity(0.09))
                .frame(height: 1)
                .padding(.vertical, 3)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .system(size: 21, weight: .bold)
        case 2: .system(size: 17.5, weight: .semibold)
        case 3: .system(size: 15, weight: .semibold)
        case 4: .system(size: 13.5, weight: .semibold)
        default: .system(size: 13, weight: .semibold)
        }
    }
}

/// Inline marks (bold, italics, code, links) stay with SwiftUI's Markdown renderer, block by block.
func inlineMarkdown(_ text: String) -> AttributedString {
    let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace,
        failurePolicy: .returnPartiallyParsedIfPossible
    )
    return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
}

private struct MarkdownListView: View {
    let items: [MarkdownListItem]
    var font: Font = .body
    var color: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    marker(item.marker)
                    Text(inlineMarkdown(item.text))
                        .font(font)
                        .foregroundStyle(color)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, CGFloat(min(item.indent / 2, 6)) * 16)
            }
        }
    }

    @ViewBuilder
    private func marker(_ marker: MarkdownListItem.Marker) -> some View {
        switch marker {
        case .bullet:
            Text("•").font(font).foregroundStyle(.secondary)
                .frame(minWidth: 12, alignment: .trailing)
        case .ordered(let number):
            Text("\(number).").font(font.monospacedDigit()).foregroundStyle(.secondary)
                .frame(minWidth: 18, alignment: .trailing)
        case .task(let checked):
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(checked ? Color.accentColor : Color.secondary.opacity(0.6))
                .frame(minWidth: 12, alignment: .trailing)
        }
    }
}

private struct MarkdownTableView: View {
    let table: MarkdownTable
    @State private var hoveredRow: Int?

    private var columnCount: Int {
        max(table.headers.count, table.rows.map(\.count).max() ?? 0)
    }

    private func isNumber(_ text: String) -> Bool {
        text.range(of: #"^\s*[-+]?[$€£R ]*\d[\d.,\s]*%?\s*$"#, options: .regularExpression) != nil
    }

    private func isNumeric(_ column: Int) -> Bool {
        let cells = table.rows.compactMap { column < $0.count && !$0[column].isEmpty ? $0[column] : nil }
        return !cells.isEmpty && cells.allSatisfy(isNumber)
    }

    private func alignment(_ column: Int) -> Alignment {
        if column < table.alignments.count {
            switch table.alignments[column] {
            case .leading: return isNumeric(column) ? .trailing : .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }
        return isNumeric(column) ? .trailing : .leading
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow(alignment: .top) {
                    ForEach(0..<columnCount, id: \.self) { column in
                        cell(
                            table.headers.indices.contains(column) ? table.headers[column] : "",
                            header: true,
                            alignment: alignment(column)
                        )
                    }
                }
                ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIndex, row in
                    GridRow(alignment: .top) {
                        ForEach(0..<columnCount, id: \.self) { column in
                            cell(
                                row.indices.contains(column) ? row[column] : "",
                                header: false,
                                alignment: alignment(column)
                            )
                            .background(hoveredRow == rowIndex ? Color.primary.opacity(0.035) : Color.clear)
                        }
                    }
                    .onHover { hovering in
                        if hovering { hoveredRow = rowIndex } else if hoveredRow == rowIndex { hoveredRow = nil }
                    }
                }
            }
            .background(Color.primary.opacity(0.02))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.primary.opacity(0.1)))
            .padding(.vertical, 1)
        }
    }

    private func cell(_ text: String, header: Bool, alignment: Alignment) -> some View {
        Text(inlineMarkdown(text))
            .font(.system(size: header ? 11.5 : 13, weight: header ? .semibold : .regular))
            .foregroundStyle(header ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            .lineSpacing(2)
            .multilineTextAlignment(alignment == .trailing ? .trailing : (alignment == .center ? .center : .leading))
            .textSelection(.enabled)
            .frame(maxWidth: 300, alignment: alignment)
            .padding(.horizontal, 12)
            .padding(.vertical, header ? 8 : 7)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.primary.opacity(header ? 0.12 : 0.06))
                    .frame(height: 1)
            }
    }
}

/// A fenced block like ```maviz m-1a2b3c4d height=360``` shows a material live, right where it was written.
struct LiveMaterialSpec: Equatable {
    var id: String
    var height: Int?

    init?(language: String?, text: String) {
        // The parser keeps the whole info string in `language` ("maviz m-1a2b3c4d height=360"), and the body may hold the id too.
        let raw = (language ?? "").replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let name = parts.first?.lowercased(), ["maviz", "ma-view", "ma-live"].contains(name) else { return nil }
        let rest = (parts.dropFirst().joined(separator: " ") + " " + text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = rest.range(of: "m-[0-9a-f]{8}", options: .regularExpression) else { return nil }
        id = String(rest[range])
        height = nil
        if let hRange = rest.range(of: "height\\s*=\\s*\\d+", options: .regularExpression) {
            height = Int(rest[hRange].filter(\.isNumber))
        } else if let number = rest.split(whereSeparator: \.isWhitespace).compactMap({ Int($0) }).first {
            height = number
        }
    }

    init(id: String, height: Int?) {
        self.id = id
        self.height = height
    }
}

private struct LiveMaterialBlock: View {
    let spec: LiveMaterialSpec
    @State private var loaded: (key: String, html: String)?

    private var material: Material? { Mind.shared.material(spec.id) }

    var body: some View {
        if let material {
            let points = CGFloat(min(max(spec.height ?? material.height ?? 420, 80), 4000))
            let key = "\(material.id)-\(material.version)-\(Int(points))"
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles.rectangle.stack").font(.caption).foregroundStyle(.secondary)
                    Text(material.title).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Button { MaterialWindows.shared.show(material.id) } label: { Image(systemName: "arrow.up.forward.square").font(.caption) }
                        .buttonStyle(.borderless).help("Open in its own window").accessibilityLabel("Open \(material.title)")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                Divider().opacity(0.5)
                if let loaded, loaded.key == key {
                    MaterialWebView(html: loaded.html, key: key).frame(height: points)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).frame(height: min(points, 160))
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(material.title)
            .task(id: key) {
                guard let store = Mind.shared.materials, let data = try? store.data(material) else { return }
                loaded = (key, MaterialRenderer.page(material, data))
            }
        } else {
            Label("Live view \(spec.id) is not ready.", systemImage: "hourglass")
                .font(.caption).foregroundStyle(.secondary)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

private struct MarkdownCodeView: View {
    let language: String?
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let language, !language.isEmpty {
                Text(language.lowercased())
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.primary.opacity(0.08)))
    }
}
