import XCTest
@testable import AssistantCore

final class TelegramTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1000)
    private func update(_ text: String, changes: [String: Any] = [:]) throws -> TelegramUpdate {
        var message: [String: Any] = ["chat": ["id": 42, "type": "private"], "from": ["id": 42, "is_bot": false], "date": 999, "text": text]
        message.merge(changes) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: ["update_id": 1, "message": message])
        return try JSONDecoder().decode(TelegramUpdate.self, from: data)
    }

    func testPairingRequiresExactCode() throws {
        let start = try update("/start ABC")
        XCTAssertEqual(start.incoming(owner: nil, code: "ABC", now: now)?.id, 42)
        XCTAssertNil(start.incoming(owner: nil, code: nil, now: now))
        XCTAssertNil(start.incoming(owner: nil, code: "ABD", now: now))
        XCTAssertNil(start.incoming(owner: 43, code: "ABC", now: now))
        XCTAssertNil(try update("run").incoming(owner: nil, code: "ABC", now: now))
    }

    func testOnlyRecentDirectOwnerMessages() throws {
        let changes: [[String: Any]] = [
            ["chat": ["id": 42, "type": "group"]], ["chat": ["id": 43, "type": "private"]],
            ["from": ["id": 42, "is_bot": true]], ["date": 699], ["date": 1100],
            ["forward_origin": ["type": "user"]], ["via_bot": ["id": 22]], ["text": NSNull()]
        ]
        for change in changes {
            XCTAssertNil(try update("/permitir", changes: change).incoming(owner: 42, code: nil, now: now))
        }
        XCTAssertEqual(try update(" Oi ").incoming(owner: 42, code: nil, now: now)?.text, "Oi")
    }

    func testLongUnicodeResponse() {
        let text = String(repeating: "a🦉", count: 5000)
        let parts = TelegramUpdate.chunks(text)
        XCTAssertEqual(parts.joined(), text)
        XCTAssertTrue(parts.allSatisfy { $0.utf16.count <= 4000 })
    }
}

extension TelegramTests {
    func testPrivatePairedAudioOnly() throws {
        for kind in ["voice", "audio"] {
            let fields: [String: Any] = ["text": NSNull(), kind: ["file_id": "abc", "file_size": 1234, "duration": 2]]
            let message = try update("", changes: fields)
            XCTAssertEqual(message.incoming(owner: 42, code: nil, now: now)?.audio?.file_id, "abc")
            XCTAssertNil(message.incoming(owner: nil, code: "abc", now: now))
            XCTAssertNil(message.incoming(owner: 41, code: nil, now: now))
            XCTAssertNil(message.incoming(owner: 42, code: nil, now: now.addingTimeInterval(301)))
            var forwarded = fields
            forwarded["forward_origin"] = ["type": "user"]
            XCTAssertNil(try update("", changes: forwarded).incoming(owner: 42, code: nil, now: now))
        }
    }

    func testOpusConversionAndCleanup() async throws {
        guard let binary = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: FileManager.default.isExecutableFile) else {
            throw XCTSkip("FFmpeg not installed")
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-v", "error", "-f", "lavfi", "-i", "sine=duration=1", "-c:a", "libopus", "-f", "ogg", "pipe:1"]
        process.standardOutput = pipe
        try process.run()
        let opus = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let path = try await TelegramAudio.withWAV(opus) { url in
            let data = try Data(contentsOf: url)
            XCTAssertEqual(data.prefix(4), Data("RIFF".utf8))
            XCTAssertTrue((32000...33000).contains(data.count))
            return url.path
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        do {
            _ = try await TelegramAudio.withWAV(Data("bad".utf8)) { _ in XCTFail("Invalid input reached the transcriber") }
            XCTFail("Expected a decoding error")
        } catch TelegramAudio.Failure.invalidAudio {}
    }
}
