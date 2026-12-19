import Foundation

/// A Markdown document split into the blocks the interface draws natively (headings, paragraphs, lists,
/// tables, code, quotes). Inline marks (bold, italics, code, links) are left in the text for the renderer.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case list([MarkdownListItem])
    case table(MarkdownTable)
    case code(language: String?, text: String)
    case quote([MarkdownBlock])
    case divider
}

public struct MarkdownListItem: Equatable, Sendable {
    public enum Marker: Equatable, Sendable {
        case bullet
        case ordered(Int)
        case task(checked: Bool)
    }

    public var indent: Int
    public var marker: Marker
    public var text: String

    public init(indent: Int, marker: Marker, text: String) {
        self.indent = indent
        self.marker = marker
        self.text = text
    }
}

public struct MarkdownTable: Equatable, Sendable {
    public enum Alignment: Equatable, Sendable {
        case leading, center, trailing
    }

    public var headers: [String]
    public var rows: [[String]]
    public var alignments: [Alignment]

    public init(headers: [String], rows: [[String]], alignments: [Alignment]) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
    }
}

public enum MarkdownParser {
    public static func parse(_ text: String) -> [MarkdownBlock] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []
        var items: [MarkdownListItem] = []
        var index = 0

        func flushParagraph() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph = []
            }
        }
        func flushQuote() {
            if !quote.isEmpty {
                let inner = parse(quote.joined(separator: "\n"))
                blocks.append(.quote(inner))
                quote = []
            }
        }
        func flushList() {
            if !items.isEmpty {
                blocks.append(.list(items))
                items = []
            }
        }
        func flushAll() {
            flushParagraph()
            flushQuote()
            flushList()
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushAll()
                let rest = String(trimmed.dropFirst(3))
                if let close = rest.range(of: "```") {
                    let language = String(rest[..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let body = String(rest[close.upperBound...]).trimmingCharacters(in: .whitespaces)
                    blocks.append(.code(language: language.isEmpty ? nil : language, text: body))
                    index += 1
                    continue
                }
                let language = rest.trimmingCharacters(in: .whitespaces)
                index += 1
                var code: [String] = []
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                if index < lines.count { index += 1 }
                blocks.append(.code(language: language.isEmpty ? nil : language, text: code.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                let next = nextNonEmpty(lines, from: index + 1)
                if next.map({ listItem($0) == nil }) ?? true { flushList() }
                index += 1
                continue
            }

            if let heading = heading(trimmed) {
                flushAll()
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            if isDivider(trimmed) {
                flushAll()
                blocks.append(.divider)
                index += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                flushList()
                var line = String(trimmed.dropFirst())
                if line.hasPrefix(" ") { line.removeFirst() }
                quote.append(line)
                index += 1
                continue
            }
            if !quote.isEmpty, !trimmed.hasPrefix(">") { flushQuote() }

            if trimmed.contains("|"),
               index + 1 < lines.count,
               let alignments = separatorAlignments(lines[index + 1]) {
                flushAll()
                let headers = splitCells(trimmed)
                let count = max(headers.count, alignments.count)
                var paddedHeaders = headers
                while paddedHeaders.count < count { paddedHeaders.append("") }
                var paddedAlignments = alignments
                while paddedAlignments.count < count { paddedAlignments.append(.leading) }
                index += 2
                var rows: [[String]] = []
                while index < lines.count {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    guard !next.isEmpty, next.contains("|") else { break }
                    var cells = splitCells(next)
                    while cells.count < count { cells.append("") }
                    if cells.count > count { cells = Array(cells.prefix(count)) }
                    rows.append(cells)
                    index += 1
                }
                blocks.append(.table(MarkdownTable(headers: paddedHeaders, rows: rows, alignments: paddedAlignments)))
                continue
            }

            if let item = listItem(line) {
                flushParagraph()
                flushQuote()
                items.append(item)
                index += 1
                continue
            }

            if !items.isEmpty, line.hasPrefix(" "), !trimmed.isEmpty {
                let last = items.removeLast()
                items.append(MarkdownListItem(indent: last.indent, marker: last.marker, text: last.text + "\n" + trimmed))
                index += 1
                continue
            }

            flushList()
            paragraph.append(trimmed)
            index += 1
        }

        flushParagraph()
        flushQuote()
        flushList()
        return blocks
    }

    // MARK: Pieces

    private static func nextNonEmpty(_ lines: [String], from start: Int) -> String? {
        var index = start
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return lines[index] }
            index += 1
        }
        return nil
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let hashes = line.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count), line.dropFirst(hashes.count).hasPrefix(" ") else { return nil }
        var text = String(line.dropFirst(hashes.count)).trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text.removeLast() }
        return (hashes.count, text.trimmingCharacters(in: .whitespaces))
    }

    private static func isDivider(_ line: String) -> Bool {
        line.range(of: #"^(-{3,}|\*{3,}|_{3,})$"#, options: .regularExpression) != nil
    }

    private static func listItem(_ line: String) -> MarkdownListItem? {
        guard let match = line.range(of: #"^\s*([-*+]|\d{1,3}[.)])\s+"#, options: .regularExpression) else { return nil }
        let indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let mark = String(line[match]).trimmingCharacters(in: .whitespaces)
        var text = String(line[match.upperBound...])
        let marker: MarkdownListItem.Marker
        if let first = mark.first, first.isNumber {
            marker = .ordered(Int(mark.dropLast()) ?? 1)
        } else {
            marker = .bullet
        }
        if marker == .bullet {
            if text.hasPrefix("[ ] ") {
                text.removeFirst(4)
                return MarkdownListItem(indent: indent, marker: .task(checked: false), text: text)
            }
            if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") {
                text.removeFirst(4)
                return MarkdownListItem(indent: indent, marker: .task(checked: true), text: text)
            }
        }
        return MarkdownListItem(indent: indent, marker: marker, text: text)
    }

    private static func separatorAlignments(_ line: String) -> [MarkdownTable.Alignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-") else { return nil }
        let cells = splitCells(trimmed)
        guard !cells.isEmpty else { return nil }
        var alignments: [MarkdownTable.Alignment] = []
        for cell in cells {
            guard cell.range(of: #"^:?-{1,}:?$"#, options: .regularExpression) != nil else { return nil }
            switch (cell.hasPrefix(":"), cell.hasSuffix(":")) {
            case (true, true): alignments.append(.center)
            case (false, true): alignments.append(.trailing)
            default: alignments.append(.leading)
            }
        }
        return alignments
    }

    static func splitCells(_ text: String) -> [String] {
        var text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|") { text.removeLast() }
        var cells: [String] = []
        var current = ""
        var characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count, characters[index + 1] == "|" {
                current.append("|")
                index += 2
                continue
            }
            if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
            index += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }
}
