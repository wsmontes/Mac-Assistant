import XCTest
@testable import AssistantCore

final class SetupTests: XCTestCase {
    private func status(_ code: Int, _ body: String) async -> DeepSeekAccount.Status {
        await DeepSeekAccount.check(key: " sk-test \n") { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
    }

    func testKeyCheckTellsTheRealReason() async {
        let ready = await status(200, #"{"is_available":true}"#), empty = await status(200, #"{"is_available":false}"#)
        let refused = await status(401, "{}"), down = await status(503, "")
        XCTAssertEqual(ready, .ready); XCTAssertEqual(empty, .noCredit); XCTAssertEqual(refused, .refused)
        guard case .unreachable = down else { return XCTFail("a server error is not a bad key") }
        let offline = await DeepSeekAccount.check(key: "k") { _ in throw URLError(.notConnectedToInternet) }
        guard case .unreachable = offline else { return XCTFail("offline is not a bad key") }
    }

    func testRepairNeverTouchesPermissionsOrKeys() {
        let text = SetupRepair.instructions(report: "{}")
        XCTAssertTrue(text.contains("never use tccutil"))
        XCTAssertTrue(text.contains("Never ask for, read or print keys"))
    }
}
