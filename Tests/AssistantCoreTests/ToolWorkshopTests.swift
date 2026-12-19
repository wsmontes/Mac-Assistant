import XCTest
@testable import AssistantCore

final class ToolWorkshopTests: XCTestCase {
    private var root: URL!
    private var store: ExtensionStore!
    private var workshop: ToolWorkshop!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("workshop-test-\(UUID().uuidString)")
        store = ExtensionStore(root: root.appendingPathComponent("Extensions"))
        workshop = ToolWorkshop(store: store)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func design(_ code: String, expect: JSONValue = ["sum": 5], network: [String] = [], folders: [String] = []) -> ToolWorkshop.Design {
        .init(name: "add_up", description: "Adds two numbers given as a and b.", language: "python", code: code,
              inputSchema: ["type": "object", "properties": ["a": ["type": "number"]]], trials: [.init(input: ["a": 2, "b": 3], expect: expect)], network: network, folders: folders, timeout: 20)
    }
    private let good = "import json,sys\nd=json.load(sys.stdin)\nprint(json.dumps({'sum': d['a']+d['b'], 'extra': 1}))"

    func testAGoodToolIsPublishedAndRuns() async throws {
        let report = try await workshop.make(design(good))
        XCTAssertTrue(report.passed, report.details.joined())
        let name = try XCTUnwrap(workshop.catalogue().first?["name"]?.string)
        XCTAssertEqual(name, "my_add_up")
        let target = try XCTUnwrap(ToolWorkshop.extensionID(callName: name))
        let output = try await store.runTool(extension: target, tool: "add_up", input: ["a": 10, "b": 4])
        XCTAssertEqual(output["sum"]?.int, 14)
        let again = try await workshop.retest(target)
        XCTAssertTrue(again.passed)
        XCTAssertEqual(try store.history(id: target).count, 1)
    }

    func testAFailedVersionLeavesTheOldOneWorking() async throws {
        _ = try await workshop.make(design(good))
        for bad in ["def broken(:", "print('{\"sum\": 6}')", "import sys; sys.exit(3)", "print('not json')"] {
            let report = try await workshop.make(design(bad))
            XCTAssertFalse(report.passed, bad)
        }
        let output = try await store.runTool(extension: "tool-add-up", tool: "add_up", input: ["a": 1, "b": 1])
        XCTAssertEqual(output["sum"]?.int, 2)
        XCTAssertEqual(store.list().count, 1)
        let better = try await workshop.make(design(good + "\n# better"))
        XCTAssertTrue(better.passed)
        XCTAssertEqual(try store.info(id: "tool-add-up").manifest?.version, "1.1.0")
    }

    func testAToolCannotReachTheNetworkOrWriteElsewhere() async throws {
        let target = root.appendingPathComponent("outside.txt")
        let code = """
        import json,sys,urllib.request
        json.load(sys.stdin)
        def tries(f):
            try: f(); return 'did it'
            except Exception: return 'stopped'
        print(json.dumps({'net': tries(lambda: urllib.request.urlopen('http://127.0.0.1:1', timeout=2)), 'write': tries(lambda: open('\(target.path)','w').write('x')),
                          'secret': tries(lambda: __import__('os').listdir('\(NSHomeDirectory())/.ssh')), 'own': tries(lambda: open('mine.txt','w').write('x'))}))
        """
        let report = try await workshop.make(design(code, expect: ["write": "stopped", "net": "stopped", "own": "did it"]))
        XCTAssertTrue(report.passed, report.details.joined())
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        // Once published the same walls stand. Its own code folder is closed too, so it cannot rewrite itself after being approved.
        let output = try await store.runTool(extension: "tool-add-up", tool: "add_up", input: [:])
        XCTAssertEqual(output["own"]?.string, "stopped")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.appendingPathComponent("tool-add-up/mine.txt").path))
    }

    func testAMadeToolNeedsApprovalLikeAnyExtension() {
        let call = ToolCallInfo(id: "1", title: "$ mcp__mac_assistant_my_unknown_go", kind: "execute", rawInput: ["command": "mcp__mac_assistant_my_unknown_go --a 1"])
        XCTAssertEqual(ExtensionTrust.extensionRun(by: call), "tool-unknown-go")
        guard case .ask = ApprovalPolicy(mode: .trusted).decide(call) else { return XCTFail("must ask") }
        XCTAssertFalse(ApprovalPolicy.allowedUnattended(call))
        XCTAssertEqual(ApprovalPolicy(mode: .unsupervised).decide(call), .allow)
        let underscored = ToolCallInfo(id: "1", title: "mcp__mac_assistant__my_add_up", kind: "execute")
        XCTAssertEqual(ExtensionTrust.extensionRun(by: underscored), "tool-add-up")
        let two = ToolCallInfo(id: "1", title: "x", kind: "execute", rawInput: ["command": "mcp__mac_assistant_my_one; mcp__mac_assistant_my_two"])
        XCTAssertEqual(ExtensionTrust.extensionRun(by: two), "")
    }

    func testAPipelineFeedsEachStepToTheNextAndMayUseOnlySafeAppTools() async throws {
        _ = try await workshop.make(design(good))
        let steps: JSONValue = [["id": "one", "tool": "tool-add-up/add_up", "input": ["a": "{{input.x}}", "b": 1]], ["id": "two", "tool": "tool-add-up/add_up", "input": ["a": "{{steps.one.sum}}", "b": 10]],
                                ["id": "keep", "tool": "app/material_save", "input": ["title": "Total {{steps.two.sum}}"]]]
        let info = try workshop.join(name: "add_twice", description: "Adds and keeps the total.", steps: steps, inputSchema: ["type": "object"], folder: nil)
        let runs = try await store.runAutomation(extension: info.id, automation: "run", input: ["x": 5], app: { name, input in ["did": .string(name), "title": input["title"] ?? .null] })
        XCTAssertNil(runs.first?.error)
        XCTAssertEqual(runs.first?.steps["keep"]?["title"]?.string, "Total 16")
        XCTAssertThrowsError(try workshop.join(name: "bad", description: "x", steps: [["id": "a", "tool": "app/config_set"]], inputSchema: ["type": "object"], folder: nil))
        XCTAssertThrowsError(try workshop.join(name: "bad", description: "x", steps: [["id": "a", "tool": "nothing/here"]], inputSchema: ["type": "object"], folder: nil))
    }

    func testWeakTestsAreRefused() async throws {
        var plan = design(good)
        plan.trials = [.init(input: [:], expect: nil)]
        let report = try await workshop.make(plan)
        XCTAssertEqual(report.stage, "form")
    }

    func testExpectedValuesMayBeGivenAsAList() {
        let answer: JSONValue = ["total": .number(3.5), "label": "3.5 reais"]
        XCTAssertTrue(ToolWorkshop.matches(answer, ["total": .number(3.5)]))
        XCTAssertTrue(ToolWorkshop.matches(answer, ["3.5 reais"]))
        XCTAssertFalse(ToolWorkshop.matches(answer, ["4 reais"]))
        XCTAssertFalse(ToolWorkshop.matches(answer, []))
    }

    func testASkippedStepIsNotAFailure() {
        XCTAssertTrue(TrailBuilder.wasSkipped(["status": "failed", "rawOutput": ["content": [["type": "text", "text": "Skipped due to a queued background completion."]]]]))
        XCTAssertFalse(TrailBuilder.wasSkipped(["status": "failed", "rawOutput": ["content": [["type": "text", "text": "No such file"]]]]))
    }
}
