import XCTest
@testable import AssistantCore

final class MaterialTests: XCTestCase {
    private var root: URL!
    private var store: MaterialStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("materials-\(UUID().uuidString)")
        store = try open()
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }
    private func open() throws -> MaterialStore { try MaterialStore(folder: root.appendingPathComponent("Visible"), support: root.appendingPathComponent("Support")) }

    func testAMaterialIsAFileTheUserCanSeeAndSurvivesARestart() throws {
        let made = try store.create(title: "Política: 2023/2026", data: Data("<h1>Olá</h1><p>Aliança contra a fome</p>".utf8), fileExtension: "html")
        XCTAssertEqual(made.file.lastPathComponent, "Política- 2023-2026.html")
        XCTAssertEqual(made.kind, .page)
        let again = try open()
        XCTAssertEqual(again.all(matching: "alianca FOME").map(\.id), [made.id])
        XCTAssertTrue(again.all(matching: "inexistente").isEmpty)
    }

    func testEveryChangeIsAVersionThatCanBeRestored() throws {
        let made = try store.create(title: "Plano", data: Data("um".utf8), fileExtension: "md")
        try store.update(made.id, data: Data("dois".utf8), note: "segundo")
        // The same content again is not a version.
        XCTAssertEqual(try store.update(made.id, data: Data("dois".utf8)).version, 2)
        let back = try store.restore(made.id, version: 1)
        XCTAssertEqual(back.version, 3)
        XCTAssertEqual(try String(contentsOf: made.file, encoding: .utf8), "um")
        XCTAssertEqual(store.versions(of: made.id).map(\.number), [3, 2, 1])
        XCTAssertEqual(try store.data(back, version: 2), Data("dois".utf8))
    }

    func testTwoWithTheSameTitleNeverOverwriteEachOther() throws {
        let a = try store.create(title: "Nota", data: Data("a".utf8), fileExtension: "txt"), b = try store.create(title: "Nota", data: Data("b".utf8), fileExtension: "txt")
        XCTAssertNotEqual(a.file, b.file)
        XCTAssertEqual(try store.update(b.id, data: Data("c".utf8)).file, b.file)
        XCTAssertEqual(try String(contentsOf: a.file, encoding: .utf8), "a")
    }

    func testShowingACorrectedPageMakesAVersionNotACopy() throws {
        let first = try store.keep(page: "<p>1</p>", title: "Gráfico", width: 900, height: 820)
        let second = try store.keep(page: "<p>2</p>", title: "Gráfico", width: 900, height: 730)
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(second.version, 2)
        XCTAssertEqual(second.height, 730)
        let later = try store.keep(page: "<p>3</p>", title: "Gráfico", width: nil, height: nil, date: Date().addingTimeInterval(200_000))
        XCTAssertNotEqual(later.id, first.id)
    }

    func testChangesMadeOutsideAreKeptAndLostFilesComeBack() throws {
        let made = try store.create(title: "Lista", data: Data("a".utf8), fileExtension: "txt")
        try "mudei no TextEdit".write(to: made.file, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.reconcile(), [.editedOutside("Lista")])
        XCTAssertEqual(store.material(made.id)?.version, 2)
        XCTAssertEqual(store.reconcile(), [])
        try FileManager.default.removeItem(at: made.file)
        XCTAssertEqual(store.reconcile(), [.broughtBack("Lista")])
        XCTAssertEqual(try String(contentsOf: made.file, encoding: .utf8), "mudei no TextEdit")
        // Renamed in Finder: follow it instead of making a second one.
        let renamed = made.file.deletingLastPathComponent().appendingPathComponent("Compras.txt")
        try FileManager.default.moveItem(at: made.file, to: renamed)
        XCTAssertEqual(store.reconcile(), [])
        XCTAssertEqual(store.material(made.id)?.title, "Compras")
    }

    func testAnUpdateDoesNotLoseWhatTheUserWroteInAnotherApp() throws {
        let made = try store.create(title: "Texto", data: Data("v1".utf8), fileExtension: "md")
        try "meu texto".write(to: made.file, atomically: true, encoding: .utf8)
        let updated = try store.update(made.id, data: Data("v do assistente".utf8))
        XCTAssertEqual(updated.version, 3)
        XCTAssertEqual(try store.data(updated, version: 2), Data("meu texto".utf8))
    }

    func testAdoptingTheSameContentTwiceDoesNothing() throws {
        try store.keep(page: "<p>igual</p>", title: "Página", width: nil, height: nil)
        let loose = root.appendingPathComponent("infografico-teste.html")
        try "<p>igual</p>".write(to: loose, atomically: true, encoding: .utf8)
        XCTAssertNil(try store.adopt(loose))
        try "<p>outro</p>".write(to: loose, atomically: true, encoding: .utf8)
        XCTAssertEqual(try store.adopt(loose)?.title, "Infografico teste")
    }

    func testProgramsAreNotMaterials() {
        XCTAssertThrowsError(try store.create(title: "x", data: Data("x".utf8), fileExtension: "command"))
        XCTAssertThrowsError(try store.create(title: "x", data: Data("x".utf8), fileExtension: "app"))
    }

    func testMarkdownBecomesSafeHTML() {
        let html = MaterialFormats.markdownHTML("# Título\n\nUm **forte** e `a*b*`.\n\n- um\n  - dentro\n- dois\n\n| A | B |\n|---|---|\n| x | 10 |\n\n<script>alert(1)</script>\n\n[ruim](javascript:alert(1)) [bom](https://a.b)")
        XCTAssertTrue(html.contains("<h1>Título</h1>"))
        XCTAssertTrue(html.contains("<strong>forte</strong>"))
        XCTAssertTrue(html.contains("<code>a*b*</code>"))
        XCTAssertTrue(html.contains("<ul><li>um<ul><li>dentro</li></ul></li><li>dois</li></ul>"), html)
        XCTAssertTrue(html.contains("<td class=\"n\">10</td>"))
        XCTAssertFalse(html.contains("<script>"))
        XCTAssertFalse(html.contains("href=\"javascript"))
        XCTAssertTrue(html.contains("<a href=\"https://a.b\">bom</a>"))
    }

    func testTablesKeepQuotedCellsAndNeverRunFormulas() throws {
        let rows = MaterialFormats.rows("nome,valor\n\"Silva, \"\"Zé\"\"\",10.5\n=1+1,007\n")
        XCTAssertEqual(rows[1], ["Silva, \"Zé\"", "10.5"])
        XCTAssertEqual(MaterialFormats.separator(of: "a;b;c\n1,5;2;3", fileExtension: "csv"), ";")
        let sheet = MaterialFormats.spreadsheetParts(rows).last!.text
        XCTAssertTrue(sheet.contains("<v>10.5</v>"))
        XCTAssertTrue(sheet.contains(">=1+1</t>"))
        XCTAssertTrue(sheet.contains(">007</t>"))
        let data = try MaterialFormats.spreadsheet(rows)
        XCTAssertEqual(data.prefix(2), Data("PK".utf8))
        let file = root.appendingPathComponent("t.xlsx"); try data.write(to: file)
        let listing = try ProcessRunner.runSync(executable: URL(fileURLWithPath: "/usr/bin/unzip"), arguments: ["-l", file.path], timeout: 10, maxOutputBytes: 10000)
        XCTAssertTrue(listing.stdoutText.contains("[Content_Types].xml"), listing.combinedText)
    }
}
