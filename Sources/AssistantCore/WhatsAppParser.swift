import Foundation

public enum DateOrder: Sendable { case dayFirst, monthFirst }

/// Parses the `_chat.txt` produced by WhatsApp's "Export chat" on iOS and Android.
///
/// iOS:     `[05/03/2024, 14:32:10] Name: text`
/// Android: `05/03/2024 14:32 - Name: text`
/// Separators, 12 or 24 hour clocks and 2 or 4 digit years vary by device language, so
/// the day/month order is inferred from the whole file.
public struct WhatsAppParser {
    public var calendar: Calendar
    /// Used only when the file is ambiguous (every date has day and month at most 12).
    public var fallbackOrder: DateOrder

    public init(calendar: Calendar = .current, fallbackOrder: DateOrder = .dayFirst) {
        self.calendar = calendar
        self.fallbackOrder = fallbackOrder
    }

    // MARK: Header detection

    struct Header { var date: String; var time: String; var rest: String }

    private static let datePattern = #"(\d{1,4}[/.\-]\d{1,2}[/.\-]\d{1,4})"#
    private static let timePattern = #"(\d{1,2}[:.]\d{2}(?:[:.]\d{2})?(?:\s?[AaPp]\.?\s?[Mm]\.?)?)"#
    private static let iosHeader = try! NSRegularExpression(pattern: "^\\[" + datePattern + ",?\\s+" + timePattern + "\\]\\s(.*)$")
    private static let androidHeader = try! NSRegularExpression(pattern: "^" + datePattern + ",?\\s+" + timePattern + "\\s-\\s(.*)$")

    /// Removes invisible direction marks and normalises exotic spaces (WhatsApp prefixes lines with U+200E
    /// and uses a narrow no-break space before AM/PM).
    static func clean(_ line: String) -> String {
        var s = line.replacingOccurrences(of: "\u{FEFF}", with: "")
        s.unicodeScalars.removeAll { [0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E].contains($0.value) }
        return s.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    static func header(in line: String) -> Header? {
        let range = NSRange(line.startIndex..., in: line)
        for regex in [iosHeader, androidHeader] {
            if let m = regex.firstMatch(in: line, range: range),
               let d = Range(m.range(at: 1), in: line), let t = Range(m.range(at: 2), in: line), let r = Range(m.range(at: 3), in: line) {
                return Header(date: String(line[d]), time: String(line[t]), rest: String(line[r]))
            }
        }
        return nil
    }

    // MARK: Parsing

    /// - Parameter files: lowercase file name to URL, used to link attachments to files on disk.
    public func parse(_ text: String, title: String, files: [String: URL] = [:]) -> WhatsAppChat {
        var raw: [Header] = []
        for rawLine in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            let line = Self.clean(String(rawLine))
            if let header = Self.header(in: line) {
                raw.append(header)
            } else if !raw.isEmpty {
                raw[raw.count - 1].rest += "\n" + line
            }
        }

        let order = detectOrder(raw.map(\.date))
        var messages: [ChatMessage] = []
        for entry in raw {
            guard let date = makeDate(entry.date, entry.time, order: order) else { continue }
            let (sender, body) = Self.splitSender(entry.rest)
            let (attachment, remaining) = Self.extractAttachment(from: body, files: files)
            messages.append(ChatMessage(
                timestamp: date, sender: sender,
                text: remaining.trimmingCharacters(in: .whitespacesAndNewlines),
                attachment: attachment
            ))
        }
        return WhatsAppChat(title: title, messages: messages)
    }

    static func splitSender(_ rest: String) -> (String?, String) {
        let firstLine = rest.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rest
        guard let range = firstLine.range(of: ": "), firstLine.distance(from: firstLine.startIndex, to: range.lowerBound) <= 80 else {
            return (nil, rest)
        }
        let sender = String(firstLine[..<range.lowerBound])
        let body = String(rest[rest.index(rest.startIndex, offsetBy: sender.count + 2)...])
        return (sender, body)
    }

    // MARK: Attachments

    private static let words = "attached|anexo|adjunto|joint|angehängt|allegato"
    private static let iosAttachment = try! NSRegularExpression(pattern: "<(?:\(words))[^:>]*:\\s*([^>]+)>", options: .caseInsensitive)
    private static let androidAttachment = try! NSRegularExpression(
        pattern: "^(.+?)\\s*\\((?:file attached|arquivo anexado|archivo adjunto|fichier joint|datei angehängt|file allegato)\\)\\s*$",
        options: .caseInsensitive
    )
    private static let omitted = try! NSRegularExpression(
        pattern: "^<?(?:media|image|video|audio|sticker|document|gif|mídia|imagem|vídeo|áudio|figurinha|documento|multimedia|imagen|archivo)\\s+(?:omitted|oculta|oculto|omitida|omitido|omitido)>?$",
        options: .caseInsensitive
    )

    static func extractAttachment(from body: String, files: [String: URL]) -> (ChatAttachment?, String) {
        func make(_ name: String) -> ChatAttachment {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return ChatAttachment(fileName: trimmed, kind: .from(fileName: trimmed), fileURL: files[trimmed.lowercased()])
        }

        let whole = NSRange(body.startIndex..., in: body)
        if let m = iosAttachment.firstMatch(in: body, range: whole), let r = Range(m.range(at: 1), in: body), let full = Range(m.range, in: body) {
            var remaining = body
            remaining.removeSubrange(full)
            return (make(String(body[r])), remaining)
        }

        var lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            if let m = androidAttachment.firstMatch(in: line, range: range), let r = Range(m.range(at: 1), in: line) {
                let attachment = make(String(line[r]))
                lines.remove(at: index)
                return (attachment, lines.joined(separator: "\n"))
            }
        }

        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if omitted.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil {
            return (ChatAttachment(fileName: nil, kind: .omitted), "")
        }
        return (nil, body)
    }

    // MARK: Dates

    private func parts(_ date: String) -> [Int] {
        date.split(whereSeparator: { "/.-".contains($0) }).compactMap { Int($0) }
    }

    func detectOrder(_ dates: [String]) -> DateOrder {
        for date in dates {
            let p = parts(date)
            guard p.count == 3, p[0] <= 31 else { continue }
            if p[0] > 12 { return .dayFirst }
            if p[1] > 12 { return .monthFirst }
        }
        return fallbackOrder
    }

    private static let timeRegex = try! NSRegularExpression(pattern: #"^(\d{1,2})[:.](\d{2})(?:[:.](\d{2}))?\s?(?:([AaPp])\.?\s?[Mm]\.?)?$"#)

    func makeDate(_ dateString: String, _ timeString: String, order: DateOrder) -> Date? {
        let p = parts(dateString)
        guard p.count == 3 else { return nil }
        let year: Int, month: Int, day: Int
        if dateString.split(whereSeparator: { "/.-".contains($0) }).first?.count == 4 {
            (year, month, day) = (p[0], p[1], p[2])
        } else {
            (day, month) = order == .dayFirst ? (p[0], p[1]) : (p[1], p[0])
            year = p[2] < 100 ? 2000 + p[2] : p[2]
        }

        let range = NSRange(timeString.startIndex..., in: timeString)
        guard let m = Self.timeRegex.firstMatch(in: timeString, range: range) else { return nil }
        func group(_ i: Int) -> String? { Range(m.range(at: i), in: timeString).map { String(timeString[$0]) } }
        var hour = Int(group(1) ?? "") ?? 0
        let minute = Int(group(2) ?? "") ?? 0
        let second = Int(group(3) ?? "") ?? 0
        if let meridiem = group(4)?.lowercased() {
            if meridiem == "p", hour < 12 { hour += 12 }
            if meridiem == "a", hour == 12 { hour = 0 }
        }
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
    }
}
