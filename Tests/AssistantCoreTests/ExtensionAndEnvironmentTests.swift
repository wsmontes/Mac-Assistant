import XCTest
@testable import AssistantCore

final class ExtensionSecurityTests: XCTestCase {
    func testNetworkPolicyRejectsHTTPSubdomainsAndDisallowedRedirects() {
        let allowed = ["api.example.com"]
        XCTAssertNoThrow(try ExtensionNetworkPolicy.validate(URL(string: "https://api.example.com/v1"), allowedHosts: allowed))
        XCTAssertThrowsError(try ExtensionNetworkPolicy.validate(URL(string: "http://api.example.com/v1"), allowedHosts: allowed))
        XCTAssertThrowsError(try ExtensionNetworkPolicy.validate(URL(string: "https://evil.example.com/v1"), allowedHosts: allowed))
        XCTAssertThrowsError(try ExtensionNetworkPolicy.validate(URL(string: "https://sub.api.example.com/v1"), allowedHosts: allowed))
        XCTAssertThrowsError(try ExtensionNetworkPolicy.validate(URL(string: "https://user:pass@api.example.com/v1"), allowedHosts: allowed))
        XCTAssertThrowsError(try ExtensionNetworkPolicy.validateRedirect(from: URL(string: "https://api.example.com/a"),
                                                                       to: URL(string: "https://evil.example.com/b"), allowedHosts: allowed))
        XCTAssertThrowsError(try ExtensionNetworkPolicy.validateRedirect(from: URL(string: "https://api.example.com/a"),
                                                                       to: URL(string: "http://api.example.com/b"), allowedHosts: allowed))
        XCTAssertNoThrow(try ExtensionNetworkPolicy.validateRedirect(from: URL(string: "https://api.example.com/a"),
                                                                    to: URL(string: "https://api.example.com/b"), allowedHosts: allowed))
    }

    func testApprovalFingerprintChangesWhenCodeOrPermissionsChange() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("approval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("console.log(1)".utf8).write(to: dir.appendingPathComponent("index.html"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("manifest.json"))
        let permissions = ExtensionPermissions(folders: [], network: ["api.example.com"], scripts: false, notifications: false)
        let first = ExtensionApproval.fingerprint(permissions: permissions, directory: dir)
        XCTAssertEqual(first, ExtensionApproval.fingerprint(permissions: permissions, directory: dir), "deterministic")

        try Data("console.log(2)".utf8).write(to: dir.appendingPathComponent("index.html"))
        let changedCode = ExtensionApproval.fingerprint(permissions: permissions, directory: dir)
        XCTAssertNotEqual(first, changedCode, "editing extension code requires a new approval")

        var changedPermissions = permissions
        changedPermissions.network = ["api.example.com", "other.example.com"]
        XCTAssertNotEqual(changedCode, ExtensionApproval.fingerprint(permissions: changedPermissions, directory: dir))
    }
}

final class EnvironmentCatalogTests: XCTestCase {
    func testCatalogueIsStructuredLocalAndNeverLeaksBridgeToken() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = ConfigStore(file: dir.appendingPathComponent("Config.json"))
        try config.set("voice.enabled", true)
        try config.set("sync.remote", "owner/private-state")
        let extensions = ExtensionStore(root: dir.appendingPathComponent("Extensions", isDirectory: true))
        let memory = MemoryStore(file: dir.appendingPathComponent("Memory.sqlite"))
        _ = try memory.remember("Prefiro respostas curtas", origin: "conductor")
        let tasks = try TaskStore(file: dir.appendingPathComponent("Tasks.sqlite"))
        _ = try tasks.create(title: "Example", instructions: "do it", origin: "codex", state: .finished)
        let routines = RoutineStore(file: dir.appendingPathComponent("Routines.json"))
        try Data(#"{"password":"super-secret","token":"bridge-secret-token-123456"}"#.utf8)
            .write(to: dir.appendingPathComponent("bridge.json"))

        let catalogue = EnvironmentCatalog.collect(toolNames: ["ping", "environment_info"], config: config, extensions: extensions,
                                                   memory: memory, tasks: tasks, routines: routines, processName: "test")
        XCTAssertEqual(catalogue["schema"]?.int, 1)
        XCTAssertEqual(catalogue["process"]?.string, "test")
        XCTAssertEqual(catalogue["capabilities"]?["mcp"]?["toolCount"]?.int, 2)
        XCTAssertEqual(catalogue["capabilities"]?["memory"]?["byOrigin"]?["conductor"]?.int, 1)
        XCTAssertEqual(catalogue["capabilities"]?["tasks"]?["byState"]?["finished"]?.int, 1)
        XCTAssertEqual(catalogue["paths"]?["bridgeInfoPresent"]?.bool, true)
        XCTAssertEqual(catalogue["host"]?["architecture"]?.string?.isEmpty, false)
        let serialized = catalogue.serialized()
        XCTAssertFalse(serialized.contains("bridge-secret-token"), "bridge token must never appear")
        XCTAssertFalse(serialized.contains("super-secret"), "file secrets must never appear")
        XCTAssertTrue(catalogue["agents"]?.array?.contains(where: { $0["id"]?.string == "codex" }) == true)
        let engines = catalogue["capabilities"]?["transcription"]?["engines"]?.array ?? []
        XCTAssertTrue(engines.contains(where: { $0["id"]?.string == "whisper" && $0["available"]?.bool == true }))
    }
}

final class VoiceLanguageTests: XCTestCase {
    func testPreferredLanguagesPrioritisesPortugueseAndEnglish() {
        XCTAssertEqual(WakeWordMatcher.preferredLanguages(["pt-BR", "es-ES"]), ["pt", "es", "en"])
        XCTAssertEqual(WakeWordMatcher.preferredLanguages(["en-US", "pt-BR"]), ["en", "pt"])
        XCTAssertEqual(WakeWordMatcher.preferredLanguages(["de-DE"]), ["de", "pt", "en"])
    }
}
