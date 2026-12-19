import Foundation

public enum TimelineFormat: String, CaseIterable, Identifiable, Sendable {
    case txt, md, html, json, csv, srt

    public var id: String { rawValue }
    public var fileExtension: String { rawValue }
    public var displayName: String {
        switch self {
        case .txt: String(localized: "Plain Text")
        case .md: "Markdown"
        case .html: String(localized: "Web Page")
        case .json: "JSON"
        case .csv: "CSV"
        case .srt: String(localized: "Subtitles (SRT)")
        }
    }

    public func render(_ timeline: Timeline, calendar: Calendar = .current) -> String {
        let r = TimelineRenderer(timeline: timeline, calendar: calendar)
        switch self {
        case .txt: return r.text()
        case .md: return r.markdown()
        case .html: return r.html()
        case .json: return r.json()
        case .csv: return r.csv()
        case .srt: return r.srt()
        }
    }
}

struct TimelineRenderer {
    let timeline: Timeline
    let calendar: Calendar

    private func format(_ date: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = pattern
        return f.string(from: date)
    }

    private func stamp(_ e: TimelineEntry) -> String { format(e.timestamp, "yyyy-MM-dd HH:mm:ss") }

    private func clock(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func attachmentLabel(_ e: TimelineEntry) -> String? {
        guard let a = e.attachment else { return nil }
        let name = a.fileName ?? "media omitted"
        var label = "\(a.kind.rawValue): \(name)"
        if let d = e.mediaDuration { label += " (\(clock(d)))" }
        return label
    }

    // MARK: Plain text

    func text() -> String {
        var out = "\(timeline.title)\n"
        if let p = timeline.period { out += "\(format(p.lowerBound, "yyyy-MM-dd")) to \(format(p.upperBound, "yyyy-MM-dd")) · \(timeline.entries.count) messages\n" }
        out += "\n"
        for e in timeline.entries {
            let who = e.sender.map { "\($0): " } ?? ""
            var line = "[\(stamp(e))] \(who)"
            if let label = attachmentLabel(e) { line += "<\(label)>" }
            if !e.text.isEmpty { line += (line.hasSuffix(" ") || line.hasSuffix(">") ? " " : "") + e.text }
            out += line + "\n"
            if let t = e.transcriptText { out += "    Transcript: \(t)\n" }
            if let error = e.transcriptionError { out += "    Transcript unavailable: \(error)\n" }
            if let d = e.imageDescription { out += "    Image: \(d)\n" }
        }
        return out
    }

    // MARK: Markdown

    func markdown() -> String {
        var out = "# \(timeline.title)\n\n"
        if !timeline.participants.isEmpty { out += "Participants: \(timeline.participants.joined(separator: ", "))\n\n" }
        var currentDay: Date?
        for e in timeline.entries {
            let day = calendar.startOfDay(for: e.timestamp)
            if day != currentDay {
                currentDay = day
                out += "## \(format(day, "EEEE, d MMMM yyyy"))\n\n"
            }
            let who = e.sender.map { "**\($0)**" } ?? "_system_"
            var line = "`\(format(e.timestamp, "HH:mm"))` \(who)"
            if let label = attachmentLabel(e) { line += " · \(label)" }
            if !e.text.isEmpty { line += ": " + e.text.replacingOccurrences(of: "\n", with: "  \n") }
            out += line + "\n\n"
            if let t = e.transcriptText { out += "> \(t.replacingOccurrences(of: "\n", with: " "))\n\n" }
            if let d = e.imageDescription { out += "> _Image:_ \(d)\n\n" }
        }
        return out
    }

    // MARK: HTML

    private func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "\n", with: "<br>")
    }

    func html() -> String {
        let first = timeline.participants.first
        var body = ""
        var currentDay: Date?
        for e in timeline.entries {
            let day = calendar.startOfDay(for: e.timestamp)
            if day != currentDay {
                currentDay = day
                body += "<div class=\"day\">\(esc(format(day, "EEEE, d MMMM yyyy")))</div>\n"
            }
            if e.sender == nil {
                body += "<div class=\"system\">\(esc(e.text))</div>\n"
                continue
            }
            let mine = e.sender == first ? " mine" : ""
            var bubble = "<div class=\"msg\(mine)\"><div class=\"who\">\(esc(e.sender ?? ""))</div>"
            if let label = attachmentLabel(e) { bubble += "<div class=\"att\">\(esc(label))</div>" }
            if !e.text.isEmpty { bubble += "<div>\(esc(e.text))</div>" }
            if let t = e.transcriptText { bubble += "<div class=\"tr\">\(esc(t))</div>" }
            if let d = e.imageDescription { bubble += "<div class=\"tr\">\(esc(d))</div>" }
            bubble += "<div class=\"time\">\(format(e.timestamp, "HH:mm"))</div></div>\n"
            body += bubble
        }
        return """
        <!doctype html>
        <html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(esc(timeline.title))</title>
        <style>
        :root { color-scheme: light dark; --bg:#f5f5f7; --card:#fff; --mine:#e8f0fe; --fg:#1d1d1f; --mute:#6e6e73; --line:#d2d2d7; }
        @media (prefers-color-scheme: dark) { :root { --bg:#1c1c1e; --card:#2c2c2e; --mine:#1f3350; --fg:#f5f5f7; --mute:#98989d; --line:#48484a; } }
        body { margin:0; background:var(--bg); color:var(--fg); font:15px/1.45 -apple-system, "SF Pro Text", system-ui, sans-serif; }
        main { max-width:720px; margin:0 auto; padding:32px 16px 64px; }
        h1 { font-size:22px; font-weight:600; margin:0 0 4px; } .sub { color:var(--mute); margin-bottom:24px; }
        .day { text-align:center; color:var(--mute); font-size:12px; margin:28px 0 12px; }
        .system { text-align:center; color:var(--mute); font-size:12px; margin:8px 0; }
        .msg { background:var(--card); border-radius:14px; padding:8px 12px; margin:6px 48px 6px 0; box-shadow:0 0 0 .5px var(--line); }
        .msg.mine { background:var(--mine); margin:6px 0 6px 48px; }
        .who { font-size:12px; font-weight:600; color:var(--mute); } .time { font-size:11px; color:var(--mute); text-align:right; }
        .att { font-size:12px; color:var(--mute); } .tr { margin-top:4px; padding-left:10px; border-left:2px solid var(--line); color:var(--mute); }
        </style></head><body><main>
        <h1>\(esc(timeline.title))</h1>
        <div class="sub">\(esc(timeline.participants.joined(separator: ", "))) · \(timeline.entries.count) messages</div>
        \(body)</main></body></html>
        """
    }

    // MARK: JSON

    func json() -> String {
        let iso = ISO8601DateFormatter()
        iso.timeZone = calendar.timeZone
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var c = enc.singleValueContainer()
            try c.encode(iso.string(from: date))
        }
        let data = (try? encoder.encode(timeline)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    // MARK: CSV

    func csv() -> String {
        func field(_ s: String?) -> String {
            let v = s ?? ""
            return v.contains(where: { ",\"\n\r".contains($0) }) ? "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : v
        }
        var out = "timestamp,sender,type,text,attachment,transcript\n"
        for e in timeline.entries {
            let type = e.sender == nil ? "system" : (e.attachment?.kind.rawValue ?? "message")
            out += [stamp(e), e.sender, type, e.text, e.attachment?.fileName, e.transcriptText].map(field).joined(separator: ",") + "\n"
        }
        return out
    }

    // MARK: SRT

    /// Each message becomes a cue positioned by its time since the first message.
    func srt() -> String {
        guard let start = timeline.entries.first?.timestamp else { return "" }
        var out = ""
        for (index, e) in timeline.entries.enumerated() {
            let from = e.timestamp.timeIntervalSince(start)
            let next = index + 1 < timeline.entries.count ? timeline.entries[index + 1].timestamp.timeIntervalSince(start) : from + 5
            let natural = max(2, e.mediaDuration ?? Double(e.text.count) * 0.06)
            let to = max(from + 0.5, min(from + natural, next))
            var lines: [String] = []
            let who = e.sender.map { "\($0): " } ?? ""
            let body = [e.text, e.transcriptText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
            lines.append(who + (body.isEmpty ? (attachmentLabel(e) ?? "") : body))
            out += "\(index + 1)\n\(OutputFormat.timestamp(from, separator: ",")) --> \(OutputFormat.timestamp(to, separator: ","))\n\(lines.joined(separator: "\n"))\n\n"
        }
        return out
    }
}
