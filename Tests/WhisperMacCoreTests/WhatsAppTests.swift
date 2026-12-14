import XCTest
@testable import WhisperMacCore

final class WhatsAppTests: XCTestCase {
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
    func parser(_ order: DateOrder = .dayFirst) -> WhatsAppParser { WhatsAppParser(calendar: calendar, fallbackOrder: order) }

    func components(_ date: Date) -> DateComponents {
        calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    }

    let ios = """
    \u{200E}[25/12/2023, 09:15:02] Ana: \u{200E}Messages and calls are end-to-end encrypted.
    [25/12/2023, 09:15:30] Ana: Bom dia!
    segunda linha da mensagem
    [25/12/2023, 09:16:10] Bruno: \u{200E}<attached: 00000012-AUDIO-2023-12-25-09-16-10.opus>
    [25/12/2023, 09:17:00] Bruno: \u{200E}<anexo: 00000013-PHOTO-2023-12-25-09-17-00.jpg>
    [25/12/2023, 09:18:00] Ana: <Media omitted>
    """

    func testParsesIOSExportWithMultilineAndAttachments() {
        let files = ["00000012-audio-2023-12-25-09-16-10.opus": URL(fileURLWithPath: "/tmp/a.opus")]
        let chat = parser().parse(ios, title: "T", files: files)
        XCTAssertEqual(chat.messages.count, 5)
        XCTAssertEqual(chat.participants, ["Ana", "Bruno"])
        XCTAssertTrue(chat.messages[0].isSystem == false)   // "Ana: Messages and calls..." has a sender in this fixture
        XCTAssertEqual(chat.messages[1].text, "Bom dia!\nsegunda linha da mensagem")
        XCTAssertEqual(chat.messages[2].attachment?.kind, .audio)
        XCTAssertEqual(chat.messages[2].attachment?.fileURL, URL(fileURLWithPath: "/tmp/a.opus"))
        XCTAssertEqual(chat.messages[3].attachment?.kind, .image)
        XCTAssertNil(chat.messages[3].attachment?.fileURL)
        XCTAssertEqual(chat.messages[4].attachment?.kind, .omitted)
        let c = components(chat.messages[2].timestamp)
        XCTAssertEqual([c.year, c.month, c.day, c.hour, c.minute, c.second], [2023, 12, 25, 9, 16, 10])
    }

    func testParsesAndroidExportAndSystemMessages() {
        let android = """
        03/04/24 21:05 - Messages and calls are end-to-end encrypted. No one outside of this chat can read them.
        03/04/24 21:06 - Carla: PTT-20240403-WA0001.opus (file attached)
        03/04/24 21:07 - Carla: VID-20240403-WA0002.mp4 (arquivo anexado)
        legenda do video
        13/04/24 08:00 - Dani: oi
        """
        let chat = parser().parse(android, title: "T")
        XCTAssertEqual(chat.messages.count, 4)
        XCTAssertTrue(chat.messages[0].isSystem)
        XCTAssertEqual(chat.messages[1].attachment?.fileName, "PTT-20240403-WA0001.opus")
        XCTAssertEqual(chat.messages[1].attachment?.kind, .audio)
        XCTAssertEqual(chat.messages[2].attachment?.kind, .video)
        XCTAssertEqual(chat.messages[2].text, "legenda do video")
        // 13/04 proves the file is day-first, so 03/04 is 3 April.
        XCTAssertEqual(components(chat.messages[1].timestamp).month, 4)
        XCTAssertEqual(components(chat.messages[1].timestamp).day, 3)
    }

    func testInfersMonthFirstAndTwelveHourClock() {
        let us = """
        [12/31/23, 11:59:59 PM] Sam: late
        [1/1/24, 12:00:05 AM] Sam: early
        """
        let chat = parser().parse(us, title: "T")
        XCTAssertEqual(chat.messages.count, 2)
        let a = components(chat.messages[0].timestamp), b = components(chat.messages[1].timestamp)
        XCTAssertEqual([a.month, a.day, a.hour], [12, 31, 23])
        XCTAssertEqual([b.month, b.day, b.hour], [1, 1, 0])
    }

    func testNarrowNoBreakSpaceBeforeMeridiem() {
        let chat = parser().parse("[31/12/2023, 11:05:00\u{202F}PM] Sam: hi", title: "T")
        XCTAssertEqual(components(chat.messages[0].timestamp).hour, 23)
    }

    func timeline() -> Timeline {
        let chat = parser().parse(ios, title: "Ana & Bruno", files: [:])
        let name = "00000012-AUDIO-2023-12-25-09-16-10.opus"
        return Timeline(chat: chat, transcripts: [name: [Segment(start: 0, end: 4.2, text: "Olá, tudo bem?")]])
    }

    func testTimelineMergesTranscriptsIntoTextAndMarkdown() {
        let t = timeline()
        let txt = TimelineFormat.txt.render(t, calendar: calendar)
        XCTAssertTrue(txt.contains("[2023-12-25 09:16:10] Bruno: <audio: 00000012-AUDIO-2023-12-25-09-16-10.opus (0:04)>"))
        XCTAssertTrue(txt.contains("Transcript: Olá, tudo bem?"))
        let md = TimelineFormat.md.render(t, calendar: calendar)
        XCTAssertTrue(md.contains("> Olá, tudo bem?"))
        XCTAssertTrue(md.contains("## "))
    }

    func testCSVEscapingAndHTMLEscaping() {
        let chat = WhatsAppChat(title: "x", messages: [
            ChatMessage(timestamp: Date(timeIntervalSince1970: 0), sender: "A", text: "say \"hi\", <b>now</b>\nnext")
        ])
        let t = Timeline(chat: chat)
        let csv = TimelineFormat.csv.render(t, calendar: calendar)
        XCTAssertTrue(csv.contains("\"say \"\"hi\"\", <b>now</b>\nnext\""))
        let html = TimelineFormat.html.render(t, calendar: calendar)
        XCTAssertTrue(html.contains("&lt;b&gt;now&lt;/b&gt;<br>next"))
        XCTAssertFalse(html.contains("<b>now</b>"))
    }

    func testJSONAndSRT() throws {
        let t = timeline()
        let json = TimelineFormat.json.render(t, calendar: calendar)
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        XCTAssertEqual((object?["entries"] as? [[String: Any]])?.count, 5)
        XCTAssertTrue(json.contains("2023-12-25T09:16:10Z"))
        let srt = TimelineFormat.srt.render(t, calendar: calendar)
        XCTAssertTrue(srt.hasPrefix("1\n00:00:00,000 --> "))
        XCTAssertTrue(srt.contains("Bruno: Olá, tudo bem?"))
    }

    func testScannerFindsExportsAndMediaRecursively() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("scan-\(UUID().uuidString)")
        let chatDir = root.appendingPathComponent("trips/Chat Ana")
        try fm.createDirectory(at: chatDir, withIntermediateDirectories: true)
        try ios.write(to: chatDir.appendingPathComponent("_chat.txt"), atomically: true, encoding: .utf8)
        try Data().write(to: chatDir.appendingPathComponent("00000012-AUDIO-x.opus"))
        try fm.createDirectory(at: root.appendingPathComponent("loose/deep"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("loose/deep/meeting.m4a"))
        try Data().write(to: root.appendingPathComponent("loose/notes.pdf"))
        defer { try? fm.removeItem(at: root) }

        let result = FolderScanner.scan([root])
        XCTAssertEqual(result.chats.map(\.lastPathComponent), ["Chat Ana"])
        XCTAssertEqual(result.media.map(\.lastPathComponent), ["meeting.m4a"])   // the chat's own opus is not listed twice
        XCTAssertEqual(result.skippedCount, 1)
    }

    func testOpensZipExport() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("zip-\(UUID().uuidString)/WhatsApp Chat - Ana")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try ios.write(to: dir.appendingPathComponent("_chat.txt"), atomically: true, encoding: .utf8)
        try Data("x".utf8).write(to: dir.appendingPathComponent("00000012-AUDIO-2023-12-25-09-16-10.opus"))
        let zip = dir.deletingLastPathComponent().appendingPathComponent("export.zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--keepParent", dir.path, zip.path]
        try p.run(); p.waitUntilExit()
        defer { try? fm.removeItem(at: dir.deletingLastPathComponent()) }

        XCTAssertTrue(WhatsAppExport.isExport(zip))
        let export = try WhatsAppExport.open(zip)
        defer { if let t = export.temporaryFolder { try? fm.removeItem(at: t) } }
        let chat = try export.load(parser: parser())
        XCTAssertEqual(chat.title, "Ana")
        XCTAssertEqual(chat.attachmentsToTranscribe.count, 1)
    }
}
