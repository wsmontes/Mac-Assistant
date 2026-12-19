import Foundation

/// Turns text kinds into pages and tables, without any outside library.
public enum MaterialFormats {
    // MARK: Tables

    public static func rows(_ text: String, separator: Character = ",") -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], cell = "", quoted = false
        let characters = Array(text.replacingOccurrences(of: "\r\n", with: "\n"))
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if quoted {
                if character == "\"" {
                    if index + 1 < characters.count, characters[index + 1] == "\"" { cell.append("\""); index += 1 } else { quoted = false }
                } else { cell.append(character) }
            } else if character == "\"" && cell.isEmpty { quoted = true }
            else if character == separator { row.append(cell); cell = "" }
            else if character == "\n" { row.append(cell); rows.append(row); row = []; cell = "" }
            else { cell.append(character) }
            index += 1
        }
        if !cell.isEmpty || !row.isEmpty { row.append(cell); rows.append(row) }
        return rows.filter { !($0.count == 1 && $0[0].isEmpty) }
    }

    /// Spreadsheets in some countries use a semicolon, because the comma is the decimal mark.
    public static func separator(of text: String, fileExtension: String) -> Character {
        if fileExtension == "tsv" { return "\t" }
        let first = text.prefix { $0 != "\n" }
        return first.filter { $0 == ";" }.count > first.filter { $0 == "," }.count ? ";" : ","
    }

    public static func tableHTML(_ rows: [[String]]) -> String {
        guard let head = rows.first else { return "" }
        let body = rows.dropFirst().map { "<tr>" + $0.map { "<td\(isNumber($0) ? " class=\"n\"" : "")>\(escape($0))</td>" }.joined() + "</tr>" }.joined()
        return "<div class=\"scroll\"><table><thead><tr>" + head.enumerated().map { "<th\(isNumeric(column: $0, rows.dropFirst()) ? " class=\"n\"" : "")>\(escape($1))</th>" }.joined() + "</tr></thead><tbody>\(body)</tbody></table></div>"
    }

    /// A column whose filled cells are all numbers, so its title lines up with them.
    private static func isNumeric(column: Int, _ rows: ArraySlice<[String]>) -> Bool {
        let cells = rows.compactMap { $0.indices.contains(column) && !$0[column].isEmpty ? $0[column] : nil }
        return !cells.isEmpty && cells.allSatisfy(isNumber)
    }

    static func isNumber(_ text: String) -> Bool { text.range(of: #"^\s*[-+]?[$€£R ]*\d[\d.,\s]*%?\s*$"#, options: .regularExpression) != nil }

    /// The parts of a spreadsheet file. Plain numbers stay numbers, and everything else is text, so nothing in a cell can run as a formula.
    public static func spreadsheetParts(_ rows: [[String]]) -> [(path: String, text: String)] {
        func column(_ index: Int) -> String { index < 26 ? String(UnicodeScalar(65 + index)!) : column(index / 26 - 1) + column(index % 26) }
        let head = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main", office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let package = "http://schemas.openxmlformats.org/package/2006"
        let data = rows.enumerated().map { number, row in
            "<row r=\"\(number + 1)\">" + row.enumerated().map { index, cell in
                let place = "\(column(index))\(number + 1)"
                if number > 0, cell.range(of: #"^-?(0|[1-9]\d{0,14})(\.\d+)?$"#, options: .regularExpression) != nil { return "<c r=\"\(place)\"><v>\(cell)</v></c>" }
                return "<c r=\"\(place)\" t=\"inlineStr\"\(number == 0 ? " s=\"1\"" : "")><is><t xml:space=\"preserve\">\(escape(cell))</t></is></c>"
            }.joined() + "</row>"
        }.joined()
        return [
            ("[Content_Types].xml", head + "<Types xmlns=\"\(package)/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/><Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/><Override PartName=\"/xl/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml\"/></Types>"),
            ("_rels/.rels", head + "<Relationships xmlns=\"\(package)/relationships\"><Relationship Id=\"rId1\" Type=\"\(office)/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>"),
            ("xl/workbook.xml", head + "<workbook xmlns=\"\(main)\" xmlns:r=\"\(office)\"><sheets><sheet name=\"Sheet1\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>"),
            ("xl/_rels/workbook.xml.rels", head + "<Relationships xmlns=\"\(package)/relationships\"><Relationship Id=\"rId1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/><Relationship Id=\"rId2\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>"),
            ("xl/styles.xml", head + "<styleSheet xmlns=\"\(main)\"><fonts count=\"2\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font><font><b/><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts><fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills><borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count=\"1\"><xf/></cellStyleXfs><cellXfs count=\"2\"><xf xfId=\"0\"/><xf fontId=\"1\" xfId=\"0\" applyFont=\"1\"/></cellXfs></styleSheet>"),
            ("xl/worksheets/sheet1.xml", head + "<worksheet xmlns=\"\(main)\"><sheetData>\(data)</sheetData></worksheet>"),
        ]
    }

    public static func spreadsheet(_ rows: [[String]]) throws -> Data {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("sheet-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: folder) }
        let parts = spreadsheetParts(rows)
        for part in parts {
            let file = folder.appendingPathComponent(part.path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try part.text.write(to: file, atomically: true, encoding: .utf8)
        }
        let output = try ProcessRunner.runSync(executable: URL(fileURLWithPath: "/usr/bin/zip"), arguments: ["-q", "-X", "-r", "-D", "book.xlsx", "."],
                                               directory: folder, timeout: 60, maxOutputBytes: 100_000)
        guard output.terminationStatus == 0 else { throw MaterialError("The spreadsheet could not be made: \(output.combinedText)") }
        return try Data(contentsOf: folder.appendingPathComponent("book.xlsx"))
    }

    // MARK: Markdown

    public static func markdownHTML(_ markdown: String) -> String {
        var html = "", paragraph: [String] = [], quote: [String] = []
        var lists: [(tag: String, indent: Int)] = []
        func closeLists(to depth: Int = 0) { while lists.count > depth { html += "</li></\(lists.removeLast().tag)>" } }
        func flush() {
            if !paragraph.isEmpty { html += "<p>" + paragraph.map(inline).joined(separator: "<br>") + "</p>"; paragraph = [] }
            if !quote.isEmpty { html += "<blockquote>" + markdownHTML(quote.joined(separator: "\n")) + "</blockquote>"; quote = [] }
        }
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index], trimmed = line.trimmingCharacters(in: .whitespaces)
            index += 1
            if trimmed.hasPrefix("```") {
                flush(); closeLists()
                var code: [String] = []
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.append(lines[index]); index += 1 }
                index += 1
                html += "<pre><code>\(escape(code.joined(separator: "\n")))</code></pre>"
            } else if trimmed.isEmpty { flush(); if index >= lines.count || listItem(lines[index]) == nil { closeLists() } }
            else if let match = trimmed.range(of: "^#{1,6} ", options: .regularExpression) {
                flush(); closeLists()
                let level = trimmed.distance(from: match.lowerBound, to: match.upperBound) - 1
                html += "<h\(level)>\(inline(String(trimmed[match.upperBound...])))</h\(level)>"
            } else if trimmed.range(of: #"^(-{3,}|\*{3,}|_{3,})$"#, options: .regularExpression) != nil { flush(); closeLists(); html += "<hr>" }
            else if trimmed.hasPrefix(">") { if !paragraph.isEmpty { flush() }; closeLists(); quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)) }
            else if trimmed.contains("|"), index < lines.count, lines[index].range(of: #"^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$"#, options: .regularExpression) != nil {
                flush(); closeLists()
                func cells(_ text: String) -> [String] {
                    var text = text.trimmingCharacters(in: .whitespaces)
                    if text.hasPrefix("|") { text.removeFirst() }
                    if text.hasSuffix("|") { text.removeLast() }
                    return text.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                }
                index += 1
                var body: [[String]] = []
                while index < lines.count, lines[index].contains("|") { body.append(cells(lines[index])); index += 1 }
                html += "<div class=\"scroll\"><table><thead><tr>" + cells(trimmed).enumerated().map { "<th\(isNumeric(column: $0, body[...]) ? " class=\"n\"" : "")>\(inline($1))</th>" }.joined() + "</tr></thead><tbody>"
                html += body.map { "<tr>" + $0.map { "<td\(isNumber($0) ? " class=\"n\"" : "")>\(inline($0))</td>" }.joined() + "</tr>" }.joined()
                html += "</tbody></table></div>"
            } else if let item = listItem(line) {
                flush()
                while let last = lists.last, last.indent > item.indent { html += "</li></\(last.tag)>"; lists.removeLast() }
                if let last = lists.last, last.indent == item.indent { html += "</li>" } else { html += "<\(item.tag)>"; lists.append((item.tag, item.indent)) }
                var text = item.text
                for (mark, box) in [("[ ] ", "☐ "), ("[x] ", "☑ "), ("[X] ", "☑ ")] where text.hasPrefix(mark) { text = box + text.dropFirst(4) }
                html += (text == item.text ? "<li>" : "<li class=\"box\">") + inline(text)
            } else if !lists.isEmpty, line.hasPrefix(" ") { html += "<br>" + inline(trimmed) }
            else { if !quote.isEmpty { flush() }; closeLists(); paragraph.append(trimmed) }
        }
        flush(); closeLists()
        return html
    }

    private static func listItem(_ line: String) -> (tag: String, indent: Int, text: String)? {
        guard let match = line.range(of: #"^\s*([-*+]|\d{1,3}[.)])\s+"#, options: .regularExpression) else { return nil }
        let mark = line[match].trimmingCharacters(in: .whitespaces)
        return (mark.first?.isNumber == true ? "ol" : "ul", line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }, String(line[match.upperBound...]))
    }

    static func inline(_ text: String) -> String {
        var out = escape(text), codes: [String] = []
        // Code first, so nothing inside it counts as a mark.
        while let range = out.range(of: "`[^`]+`", options: .regularExpression) {
            codes.append("<code>\(out[range].dropFirst().dropLast())</code>")
            out.replaceSubrange(range, with: "\u{1}\(codes.count - 1)\u{2}")
        }
        for (pattern, template) in [
            (#"!\[([^\]]*)\]\((data:image/[^)\s]+)\)"#, "<img alt=\"$1\" src=\"$2\">"), (#"\[([^\]]+)\]\(((?:https?|mailto):[^)\s]+)\)"#, "<a href=\"$2\">$1</a>"),
            (#"\*\*(.+?)\*\*"#, "<strong>$1</strong>"), (#"__(.+?)__"#, "<strong>$1</strong>"), (#"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])"#, "<em>$1</em>"),
            (#"(?<!\w)_(?!\s)(.+?)(?<!\s)_(?!\w)"#, "<em>$1</em>"), (#"~~(.+?)~~"#, "<del>$1</del>"),
        ] { out = out.replacingOccurrences(of: pattern, with: template, options: .regularExpression) }
        for (index, code) in codes.enumerated() { out = out.replacingOccurrences(of: "\u{1}\(index)\u{2}", with: code) }
        return out
    }

    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
