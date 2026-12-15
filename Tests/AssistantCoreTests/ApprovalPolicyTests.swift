import XCTest
@testable import AssistantCore

final class ApprovalPolicyTests: XCTestCase {
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("policy-work", isDirectory: true)

    func call(_ kind: String, _ input: [String: String] = [:]) -> ToolCallInfo {
        ToolCallInfo(id: "1", title: "t", kind: kind, rawInput: .object(input.mapValues { .string($0) }))
    }

    func guided(folder: URL? = nil, neverDelete: Bool = false) -> ApprovalPolicy {
        ApprovalPolicy(mode: .guided, rules: GuidedRules(instructions: "x", workFolder: folder, neverDelete: neverDelete))
    }

    func testFreeAllowsEverything() {
        let policy = ApprovalPolicy(mode: .free)
        XCTAssertEqual(policy.decide(call("execute", ["command": "rm -rf ~/x"])), .allow)
    }

    func testAskEachAllowsReadsOnlyWhenEnabled() {
        var policy = ApprovalPolicy(mode: .askEach)
        XCTAssertEqual(policy.decide(call("read", ["path": "/tmp/a"])), .allow)
        XCTAssertEqual(policy.decide(call("edit", ["path": "/tmp/a"])), .ask(reason: nil))
        XCTAssertEqual(policy.decide(call("execute", ["command": "ls"])), .ask(reason: nil))
        policy.autoAllowReads = false
        XCTAssertEqual(policy.decide(call("read", ["path": "/tmp/a"])), .ask(reason: nil))
    }

    func testGuidedBlocksPathsOutsideWorkFolder() {
        let policy = guided(folder: folder)
        XCTAssertEqual(policy.decide(call("edit", ["path": folder.appendingPathComponent("out.md").path])), .allow)
        XCTAssertEqual(policy.decide(call("edit", ["path": "relative/out.md"])), .allow)
        guard case .deny = policy.decide(call("edit", ["path": "/Users/someone/Documents/x.md"])) else { return XCTFail("outside path must be denied") }
        guard case .deny = policy.decide(call("execute", ["command": "cp a.txt /etc/hosts"])) else { return XCTFail("command touching outside must be denied") }
        guard case .deny = policy.decide(call("edit", ["path": folder.path + "/../escape.md"])) else { return XCTFail("dot-dot escape must be denied") }
    }

    func testRedirectsToDevNullAreNotOutsideAccess() {
        let policy = guided(folder: folder)
        XCTAssertEqual(policy.decide(call("execute", ["command": "ls -la out 2>/dev/null || echo none"])), .allow)
    }

    func testSiblingFolderWithSamePrefixIsOutside() {
        let policy = guided(folder: folder)
        guard case .deny = policy.decide(call("edit", ["path": folder.path + "-other/x"])) else { return XCTFail("prefix sibling must be outside") }
    }

    func testReadsOfSystemToolsAreAllowedInsideAConfinedFolder() {
        let policy = guided(folder: folder)
        XCTAssertEqual(policy.decide(call("read", ["path": "/usr/bin/env"])), .allow)
        guard case .deny = policy.decide(call("read", ["path": "/Users/someone/Documents/secret.txt"])) else { return XCTFail() }
    }

    func testNeverDeleteBlocksDeletesAndDestructiveCommands() {
        let policy = guided(neverDelete: true)
        guard case .deny = policy.decide(call("delete", ["path": "/tmp/a"])) else { return XCTFail() }
        for command in ["rm -rf build", "ls && rm a", "find . -name '*.tmp' -delete", "git clean -fd", "git push --force origin main", "git reset --hard HEAD~1"] {
            guard case .deny = policy.decide(call("execute", ["command": command])) else { return XCTFail("should deny: \(command)") }
        }
        for command in ["ls -la", "cat notes.txt", "echo firmware", "git status", "swift build"] {
            XCTAssertEqual(policy.decide(call("execute", ["command": command])), .allow, command)
        }
    }

    func testReplacingItselfAsksInGuidedMode() {
        let update = call("execute", ["command": "mcp__mac_assistant_self_update start --reason 'new tool'"])
        guard case .ask = guided(neverDelete: false).decide(update) else { return XCTFail("self_update must ask") }
        XCTAssertEqual(ApprovalPolicy(mode: .free).decide(update), .allow)
        XCTAssertFalse(ApprovalPolicy.allowedUnattended(update))
    }

    // The exact question OMP 19.6 sends before running code.
    private let evalQuestion: JSONValue = [
        "mode": "form", "message": "Allow tool: eval\nLanguage: javascript\nCode:\n// see /tmp\nawait computer.windows()",
        "requestedSchema": ["type": "object", "required": ["value"], "properties": ["value": [
            "type": "string", "enum": ["Approve", "Approve eval for this session", "Deny"]]]],
    ]

    func testCodeApprovalsFollowTheMode() throws {
        guard case .approval(let call, let options) = AgentQuestion(evalQuestion) else { return XCTFail("must be an approval") }
        XCTAssertTrue(call.title.hasPrefix("eval: "))
        XCTAssertEqual(options.map(\.kind), ["allow_once", "allow_always", "reject_once"])
        XCTAssertEqual(AgentQuestion.reply(options[0]), ["action": "accept", "content": ["value": "Approve"]])
        XCTAssertEqual(AgentQuestion.reply(nil), ["action": "decline"])

        XCTAssertEqual(ApprovalPolicy(mode: .free).decide(call), .allow)
        XCTAssertEqual(ApprovalPolicy(mode: .askEach).decide(call), .ask(reason: nil))
        guard case .ask = guided(neverDelete: true).decide(call) else { return XCTFail("rules cannot check code, so ask") }
        XCTAssertFalse(ApprovalPolicy.allowedUnattended(call))
    }

    func testBrowserCodeStartsPerceptionAndOtherCodeDoesNot() {
        func detect(_ code: String) -> PerceptionActivation? {
            PerceptionActivationPolicy.detect(name: "eval", title: "[js] Step", kind: "execute", rawInput: ["code": .string(code)], defaultBrowserApp: "Google Chrome")
        }
        XCTAssertEqual(detect("const t = await browser.open({ name: 'a', url: 'https://x.test' })")?.target.app, "Google Chrome")
        XCTAssertNil(detect("await computer.windows()"))
    }

    func testOnlyRealApprovalsAreTreatedAsApprovals() {
        // A folder-wide or permanent grant is never offered, and the plain yes is the one used.
        guard case .approval(_, let options) = AgentQuestion(["message": "Allow tool: write\nPath: a", "requestedSchema": ["properties": ["value": [
            "enum": ["Approve Directory: src", "Always Approve Directory: src", "Approve Once", "Deny"]]]]]) else { return XCTFail() }
        XCTAssertEqual(options.map(\.id), ["Approve Once", "Deny"])
        // Same shape, but not an approval.
        guard case .other(let reply) = AgentQuestion(["message": "Pick one", "requestedSchema": ["properties": ["value": ["enum": ["Approve", "Deny"]]]]]) else { return XCTFail() }
        XCTAssertEqual(reply, AgentQuestion.declined)
    }

    func testFormsSendTheAssistantBackToPlainText() {
        guard case .other(let reply) = AgentQuestion(["message": "Fill in the form", "requestedSchema": ["properties": [
            "drink": ["type": "string", "oneOf": [["const": "tea"]]], "drink__other": ["type": "string"]]]]) else { return XCTFail() }
        XCTAssertEqual(reply, ["action": "accept", "content": ["drink__other": .string(AgentQuestion.askInText)]])
    }

    func testNeverOverwriteAsksWhenFileExists() throws {
        let existing = FileManager.default.temporaryDirectory.appendingPathComponent("exists-\(UUID().uuidString).txt")
        try "x".write(to: existing, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: existing) }
        let policy = guided(neverDelete: true)
        guard case .ask = policy.decide(call("edit", ["path": existing.path])) else { return XCTFail("existing file must ask") }
        XCTAssertEqual(policy.decide(call("edit", ["path": existing.path + ".new"])), .allow)
    }

    func testPromptsMentionTheRules() {
        let policy = ApprovalPolicy(mode: .guided, rules: GuidedRules(instructions: "Only touch the Q3 folder", workFolder: folder, neverDelete: true))
        let text = AgentPrompts.system(for: policy, helperAvailable: true)
        XCTAssertTrue(text.contains("Only touch the Q3 folder"))
        XCTAssertTrue(text.contains(folder.path))
        XCTAssertTrue(text.contains("whatsapp_export_timeline"))
        XCTAssertTrue(AgentPrompts.system(for: ApprovalPolicy(mode: .free), helperAvailable: false).contains("irreversible"))
    }
}
