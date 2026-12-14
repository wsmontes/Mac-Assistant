import XCTest
@testable import WhisperMacCore

private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest, Data) -> (Int, Data))?
    nonisolated(unsafe) static var requests: [(URLRequest, Data)] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(buffer, count: n) }
            stream.close()
        } else { body = request.httpBody ?? Data() }
        Self.requests.append((request, body))
        let (status, data) = Self.handler?(request, body) ?? (500, Data())
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class APITranscriptionTests: XCTestCase {
    var session: URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: c)
    }
    let config = APIConfig(baseURL: URL(string: "https://api.example.com/v1")!, model: "whisper-1", apiKey: "sk-secret")

    override func setUp() { StubProtocol.requests = [] }

    func sampleAudio() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("api-\(UUID().uuidString).aiff")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-o", url.path, "One two three four five six seven eight nine ten."]
        try p.run(); p.waitUntilExit()
        return url
    }

    func testSendsAuthorizedMultipartRequestAndParsesSegments() async throws {
        let audio = try sampleAudio(); defer { try? FileManager.default.removeItem(at: audio) }
        StubProtocol.handler = { _, _ in (200, Data(#"{"text":"hi","segments":[{"start":0.0,"end":1.5,"text":" Hello there."}]}"#.utf8)) }
        let engine = APITranscriptionEngine(config: config, session: session)
        let segments = try await engine.transcribe(fileURL: audio, language: "en")

        XCTAssertEqual(segments, [Segment(start: 0, end: 1.5, text: "Hello there.")])
        let (request, body) = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/audio/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-secret")
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"model\"\r\n\r\nwhisper-1"))
        XCTAssertTrue(text.contains("name=\"language\"\r\n\r\nen"))
        XCTAssertTrue(text.contains("name=\"response_format\"\r\n\r\nverbose_json"))
        XCTAssertTrue(text.contains("name=\"file\"; filename=\"audio.m4a\""))
        XCTAssertFalse(text.contains("sk-secret"), "the key must only travel in the header")
    }

    func testLongAudioIsChunkedAndOffsetsAreApplied() async throws {
        let audio = try sampleAudio(); defer { try? FileManager.default.removeItem(at: audio) }
        let measured = await AudioExtractor.duration(of: audio)
        let duration = try XCTUnwrap(measured)
        XCTAssertGreaterThan(duration, 2.5)
        StubProtocol.handler = { _, _ in (200, Data(#"{"text":"part"}"#.utf8)) }
        let engine = APITranscriptionEngine(config: APIConfig(baseURL: config.baseURL, model: "gpt-4o-transcribe", apiKey: "k"), chunkSeconds: 2, session: session)
        let segments = try await engine.transcribe(fileURL: audio, language: nil)

        XCTAssertGreaterThanOrEqual(StubProtocol.requests.count, 2)
        XCTAssertEqual(segments.first?.start, 0)
        XCTAssertEqual(segments[1].start, 2)           // second chunk starts where the first ended
        let first = String(decoding: StubProtocol.requests[0].1, as: UTF8.self)
        XCTAssertTrue(first.contains("name=\"response_format\"\r\n\r\njson"))   // non-whisper models only return text
    }

    func testServerErrorsSurfaceTheMessageWithoutTheKey() async throws {
        let audio = try sampleAudio(); defer { try? FileManager.default.removeItem(at: audio) }
        StubProtocol.handler = { _, _ in (401, Data(#"{"error":{"message":"Incorrect API key provided"}}"#.utf8)) }
        do {
            _ = try await APITranscriptionEngine(config: config, session: session).transcribe(fileURL: audio, language: nil)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Cloud API: Incorrect API key provided")
            XCTAssertFalse(error.localizedDescription.contains("sk-secret"))
        }
    }

    func testRefusesPlainHTTPToRemoteHosts() async throws {
        let bad = APIConfig(baseURL: URL(string: "http://example.com/v1")!, model: "whisper-1", apiKey: "k")
        do {
            _ = try await APITranscriptionEngine(config: bad, session: session).transcribe(fileURL: URL(fileURLWithPath: "/tmp/x"), language: nil)
            XCTFail("expected an error")
        } catch { XCTAssertTrue(error is APITranscriptionError) }
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    func testSettingsSurviveTheEnvironmentRoundTrip() {
        let s = TranscriptionSettings(engine: .api, model: .small, language: "pt", api: config)
        XCTAssertEqual(TranscriptionSettings(environment: s.environment), s)
    }
}
