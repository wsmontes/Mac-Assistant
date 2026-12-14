import XCTest
@testable import WhisperMacCore

final class OutputFormatTests: XCTestCase {
    let segments = [
        Segment(start: 0, end: 1.5, text: "Hello"),
        Segment(start: 3661.007, end: 3662, text: "World"),
    ]

    func testSRT() {
        XCTAssertEqual(
            OutputFormat.srt.render(segments),
            "1\n00:00:00,000 --> 00:00:01,500\nHello\n\n2\n01:01:01,007 --> 01:01:02,000\nWorld\n"
        )
    }

    func testVTT() {
        XCTAssertEqual(
            OutputFormat.vtt.render(segments),
            "WEBVTT\n\n00:00:00.000 --> 00:00:01.500\nHello\n\n01:01:01.007 --> 01:01:02.000\nWorld\n"
        )
    }

    func testTXT() {
        XCTAssertEqual(OutputFormat.txt.render(segments), "Hello\nWorld\n")
    }
}
