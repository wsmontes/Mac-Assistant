import XCTest
@testable import AssistantCore

final class ExtensionStoreTests: XCTestCase {
    var root: URL!
    var store: ExtensionStore!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ext-\(UUID().uuidString)", isDirectory: true)
        store = ExtensionStore(root: root)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func writeManifest(_ id: String, _ object: JSONValue) throws {
        let dir = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try object.serialized().write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    }

    // MARK: Validator

    func testValidatorReportsPathsAndReasons() {
        let validator = JSONSchemaValidator(schema: ExtensionSchema.value)
        let errors = validator.validate(["schema": 2, "id": "Bad Id", "name": "", "version": "1.0", "extra": true,
                                         "windows": [["id": "main", "title": "T"]]])
        let text = errors.joined(separator: "\n")
        XCTAssertTrue(text.contains("/schema: must be 1"))
        XCTAssertTrue(text.contains("/id: \"Bad Id\" does not match"))
        XCTAssertTrue(text.contains("/name: shorter than 1"))
        XCTAssertTrue(text.contains("/version"))
        XCTAssertTrue(text.contains("/extra: not allowed here"))
        XCTAssertTrue(text.contains("/windows/0/entry: required but missing"))
    }

    func testValidatorAcceptsAMinimalManifest() {
        XCTAssertEqual(JSONSchemaValidator(schema: ExtensionSchema.value).validate(["schema": 1, "id": "ok-one", "name": "Ok", "version": "1.2.3"]), [])
    }

    // MARK: Store

    func testCreateScaffoldsAValidExtensionWithHistory() throws {
        try store.create(id: "hello-board", name: "Hello Board", description: "Says hello <b>")
        let info = try store.info(id: "hello-board")
        XCTAssertTrue(info.isValid, info.problems.joined(separator: "; "))
        XCTAssertEqual(info.manifest?.windows?.first?.entry, "index.html")
        let html = try String(contentsOf: info.directory.appendingPathComponent("index.html"), encoding: .utf8)
        XCTAssertTrue(html.contains("Says hello &lt;b&gt;"), "description must be escaped in the starter")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.docsFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.schemaFile.path))
        XCTAssertEqual(try store.history(id: "hello-board").first?.message, "Create hello-board")
        XCTAssertThrowsError(try store.create(id: "hello-board", name: "x", description: "x"))
        XCTAssertThrowsError(try store.create(id: "../evil", name: "x", description: "x"))
    }

    func testListFlagsBrokenExtensionsInsteadOfHidingThem() throws {
        try store.bootstrap()
        try writeManifest("good-one", ["schema": 1, "id": "good-one", "name": "Good", "version": "1.0.0"])
        try writeManifest("wrong-id", ["schema": 1, "id": "other", "name": "W", "version": "1.0.0"])
        try writeManifest("missing-entry", ["schema": 1, "id": "missing-entry", "name": "M", "version": "1.0.0",
                                            "windows": [["id": "main", "title": "T", "entry": "nope.html"]]])
        try writeManifest("path-escape", ["schema": 1, "id": "path-escape", "name": "P", "version": "1.0.0",
                                          "windows": [["id": "main", "title": "T", "entry": "../x.html"]]])
        try writeManifest("broad", ["schema": 1, "id": "broad", "name": "B", "version": "1.0.0", "permissions": ["folders": ["~"]]])
        try writeManifest("no-scripts", ["schema": 1, "id": "no-scripts", "name": "N", "version": "1.0.0",
                                         "tools": [["name": "t", "description": "d", "command": ["true"]]]])
        let list = Dictionary(uniqueKeysWithValues: store.list().map { ($0.id, $0) })
        XCTAssertTrue(list["good-one"]?.isValid == true)
        XCTAssertTrue(list["wrong-id"]?.problems.joined().contains("must equal the folder name") == true)
        XCTAssertTrue(list["missing-entry"]?.problems.joined().contains("does not exist") == true)
        XCTAssertTrue(list["path-escape"]?.problems.joined().contains("relative path inside") == true)
        XCTAssertTrue(list["broad"]?.problems.joined().contains("too broad") == true)
        XCTAssertTrue(list["no-scripts"]?.problems.joined().contains("permissions/scripts") == true)
    }

    func testRevertRestoresAnEarlierVersion() throws {
        try store.create(id: "notes", name: "Notes", description: "d")
        let index = root.appendingPathComponent("notes/index.html")
        let original = try String(contentsOf: index, encoding: .utf8)
        let first = try XCTUnwrap(store.history(id: "notes").first?.hash)

        try "BROKEN".write(to: index, atomically: true, encoding: .utf8)
        try "extra".write(to: root.appendingPathComponent("notes/extra.js"), atomically: true, encoding: .utf8)
        try store.commit("Update notes")
        XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), "BROKEN")

        try store.revert(id: "notes", to: first)
        XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("notes/extra.js").path), "files added later must go away")
        XCTAssertTrue(try store.history(id: "notes").first?.message.hasPrefix("Revert notes") == true)
        XCTAssertThrowsError(try store.revert(id: "notes", to: "--force"))
    }

    func testRunToolPassesJSONThroughAndReportsFailures() async throws {
        try store.bootstrap()
        let dir = root.appendingPathComponent("tools-demo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        import json, sys, os
        d = json.load(sys.stdin)
        if d.get("fail"): sys.exit("boom: " + d["fail"])
        print(json.dumps({"words": len(d["text"].split()), "dir": os.path.basename(os.environ["ASSISTANT_EXTENSION_DIR"])}))
        """.write(to: dir.appendingPathComponent("count.py"), atomically: true, encoding: .utf8)
        try writeManifest("tools-demo", ["schema": 1, "id": "tools-demo", "name": "T", "version": "1.0.0",
                                         "permissions": ["scripts": true],
                                         "tools": [["name": "count", "description": "d", "command": ["python3", "count.py"], "timeoutSeconds": 20]]])

        let ok = try await store.runTool(extension: "tools-demo", tool: "count", input: ["text": "one two three"])
        XCTAssertEqual(ok["words"]?.int, 3)
        XCTAssertEqual(ok["dir"]?.string, "tools-demo")
        do {
            _ = try await store.runTool(extension: "tools-demo", tool: "count", input: ["fail": "now"])
            XCTFail("expected a failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("boom: now")) }
        do {
            _ = try await store.runTool(extension: "tools-demo", tool: "missing", input: [:])
            XCTFail("expected a failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("no tool named")) }
    }
}
