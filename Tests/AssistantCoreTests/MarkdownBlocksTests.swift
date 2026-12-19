import XCTest
@testable import AssistantCore

final class MarkdownBlocksTests: XCTestCase {
    func testHeadingsAndParagraphsBecomeTheirOwnBlocks() {
        let blocks = MarkdownParser.parse("""
        ## Títulos por seleção

        Brasil 5 · Alemanha 4 · Itália 4
        """)
        XCTAssertEqual(blocks, [
            .heading(level: 2, text: "Títulos por seleção"),
            .paragraph("Brasil 5 · Alemanha 4 · Itália 4"),
        ])
    }

    func testATableIsParsedWithHeaderRowsAndNumericAlignmentHint() {
        let blocks = MarkdownParser.parse("""
        | Ano | Sede | Campeão |
        |---|---|---|
        | 1930 | Uruguai | Uruguai |
        | 2026 | EUA/Canadá/México | Espanha |
        """)
        XCTAssertEqual(blocks, [
            .table(MarkdownTable(
                headers: ["Ano", "Sede", "Campeão"],
                rows: [["1930", "Uruguai", "Uruguai"], ["2026", "EUA/Canadá/México", "Espanha"]],
                alignments: [.leading, .leading, .leading]
            )),
        ])
    }

    func testTableAlignmentSeparatorsAreHonored() {
        let blocks = MarkdownParser.parse("""
        | Item | Valor | Nota |
        |:---|:---:|---:|
        | Café | 12,50 | bom |
        """)
        guard case .table(let table) = blocks.first else { return XCTFail("expected a table") }
        XCTAssertEqual(table.alignments, [.leading, .center, .trailing])
    }

    func testPipesInsideACellCanBeEscaped() {
        let blocks = MarkdownParser.parse("""
        | Expressão | Sentido |
        |---|---|
        | a \\| b | ou |
        """)
        guard case .table(let table) = blocks.first else { return XCTFail("expected a table") }
        XCTAssertEqual(table.rows, [["a | b", "ou"]])
    }

    func testListsKeepMarkersIndentationAndTaskBoxes() {
        let blocks = MarkdownParser.parse("""
        Recomendações:
        - Primeiro
          - Aninhado
        1. Numerado
        - [x] Feito
        - [ ] Pendente
        """)
        XCTAssertEqual(blocks, [
            .paragraph("Recomendações:"),
            .list([
                MarkdownListItem(indent: 0, marker: .bullet, text: "Primeiro"),
                MarkdownListItem(indent: 2, marker: .bullet, text: "Aninhado"),
                MarkdownListItem(indent: 0, marker: .ordered(1), text: "Numerado"),
                MarkdownListItem(indent: 0, marker: .task(checked: true), text: "Feito"),
                MarkdownListItem(indent: 0, marker: .task(checked: false), text: "Pendente"),
            ]),
        ])
    }

    func testCodeFencesKeepTheirContentAndLanguage() {
        let blocks = MarkdownParser.parse("""
        Exemplo:

        ```swift
        let x = "# não é título"
        ```

        Fim.
        """)
        XCTAssertEqual(blocks, [
            .paragraph("Exemplo:"),
            .code(language: "swift", text: "let x = \"# não é título\""),
            .paragraph("Fim."),
        ])
    }

    func testASingleLineFenceDoesNotSwallowWhatComesNext() {
        let blocks = MarkdownParser.parse("""
        ```maviz m-1a2b3c4d height=360```
        Depois.
        """)
        XCTAssertEqual(blocks, [
            .code(language: "maviz m-1a2b3c4d height=360", text: ""),
            .paragraph("Depois."),
        ])
    }

    func testQuotesAreParsedRecursivelyAndDividersBecomeDividers() {
        let blocks = MarkdownParser.parse("""
        > Uma frase
        > **forte**

        ---

        Depois.
        """)
        XCTAssertEqual(blocks, [
            .quote([.paragraph("Uma frase\n**forte**")]),
            .divider,
            .paragraph("Depois."),
        ])
    }

    func testPlainTextStaysOneParagraph() {
        XCTAssertEqual(MarkdownParser.parse("Olá, tudo bem?"), [.paragraph("Olá, tudo bem?")])
    }
}
