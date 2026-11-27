import BenchCore
import Foundation
import Testing

@testable import BenchSyntax

/// Code colors (D-008): tree-sitter grammars with their own highlight queries.
struct SyntaxColorTests {
    @Test(arguments: CodeLanguage.all)
    func everyGrammarLoadsAndItsQueryCompiles(_ language: CodeLanguage) async {
        #expect(language.grammar() != nil)
        #expect(await SyntaxColors().query(for: language) != nil, "\(language.name)'s highlight query doesn't compile")
    }

    @Test func languagesComeFromNamesExtensionsAndShebangs() {
        #expect(CodeLanguage.detect(path: "Sources/App.swift")?.name == "swift")
        #expect(CodeLanguage.detect(path: "web/src/App.TSX")?.name == "tsx")
        #expect(CodeLanguage.detect(path: "deploy/Dockerfile")?.name == "dockerfile")
        #expect(CodeLanguage.detect(path: "Dockerfile.dev")?.name == "dockerfile")
        #expect(CodeLanguage.detect(path: "go.mod")?.name == "gomod")
        #expect(CodeLanguage.detect(path: "bin/tool", text: "#!/usr/bin/env -S python3.12 -u\nprint(1)")?.name == "python")
        #expect(CodeLanguage.detect(path: "bin/run", text: "#!/bin/bash\necho hi")?.name == "bash")
        #expect(CodeLanguage.detect(path: "bin/run", text: "echo hi") == nil)
        // Upstream's Mac has no Svelte grammar either.
        #expect(CodeLanguage.detect(path: "src/routes/+page.svelte") == nil)
        #expect(CodeLanguage.detect(path: "notes.txt") == nil)
    }

    /// The text of each run, with its kind.
    static func pieces(_ runs: [CodeRun], in text: String) -> [String: CodeKind] {
        let source = text as NSString
        var result: [String: CodeKind] = [:]
        for run in runs { result[source.substring(with: NSRange(location: run.start, length: run.length))] = run.kind }
        return result
    }

    @Test func swiftIsColored() async throws {
        let text = "import Foundation\n// a note\nstruct Box { let size = 42; func name() -> String { \"box\" } }\n"
        let runs = try #require(await SyntaxColors().runs(in: text, path: "Box.swift"))
        let pieces = Self.pieces(runs, in: text)
        #expect(pieces["import"] == .keyword)
        #expect(pieces["struct"] == .keyword)
        #expect(pieces["// a note"] == .comment)
        #expect(pieces["42"] == .number)
        #expect(pieces["\"box\""] == .string || pieces["box"] == .string)
        #expect(await SyntaxColors().runs(in: text, path: "Box.svelte") == nil)
        #expect(await SyntaxColors().runs(in: "", path: "Empty.swift") == nil)
    }

    @Test func goAndPythonAreColored() async throws {
        let go = "package main\n\nfunc main() { fmt.Println(\"hi\") }\n"
        let goPieces = Self.pieces(try #require(await SyntaxColors().runs(in: go, path: "main.go")), in: go)
        #expect(goPieces["package"] == .keyword && goPieces["func"] == .keyword)
        let python = "def greet(name):\n    return 'hi ' + name  # say hi\n"
        let pyPieces = Self.pieces(try #require(await SyntaxColors().runs(in: python, path: "greet.py")), in: python)
        #expect(pyPieces["def"] == .keyword && pyPieces["return"] == .keyword && pyPieces["# say hi"] == .comment)
    }

    @Test func bothSidesOfADiffAreColored() async throws {
        let lines = [
            DiffLine(id: 0, kind: .context, text: "func old() {", oldNumber: 1, newNumber: 1),
            DiffLine(id: 1, kind: .removed, text: "    let a = 1", oldNumber: 2, newNumber: nil),
            DiffLine(id: 2, kind: .added, text: "    let b = \"two\"", oldNumber: nil, newNumber: 2),
            DiffLine(id: 3, kind: .context, text: "}", oldNumber: 3, newNumber: 3),
        ]
        let colored = await SyntaxColors().colored(lines, path: "A.swift")
        #expect(colored.map(\.text) == lines.map(\.text))
        let removed = Self.pieces(try #require(colored[1].code), in: lines[1].text)
        #expect(removed["let"] == .keyword && removed["1"] == .number)
        let added = Self.pieces(try #require(colored[2].code), in: lines[2].text)
        #expect(added["let"] == .keyword)
        #expect(colored[0].code?.contains { $0.kind == .keyword } == true)
        // A language without a grammar comes back as it was.
        #expect(await SyntaxColors().colored(lines, path: "A.svelte") == lines)
    }
}
