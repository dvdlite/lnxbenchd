import Foundation
import Grammar_bash
import Grammar_c
import Grammar_css
import Grammar_dockerfile
import Grammar_go
import Grammar_gomod
import Grammar_html
import Grammar_javascript
import Grammar_json
import Grammar_markdown
import Grammar_python
import Grammar_rust
import Grammar_sql
import Grammar_swift
import Grammar_toml
import Grammar_typescript
import Grammar_yaml

/// A language lnxbenchd can color: its tree-sitter grammar and the highlight
/// queries to run over it, in order (a language's own first, then the one
/// it builds on, as upstream's `SyntaxColors.highlightQuery` combines them).
/// lnxbenchd's own table, not CodeEditLanguages' (which has no licence); the
/// grammars are the ones upstream's CodeEditLanguages 0.1.21 was built from.
public struct CodeLanguage: Sendable, Hashable {
    public let name: String
    /// Highlight query names in `Queries.highlights`.
    let queries: [String]
    /// The grammar's `tree_sitter_<name>()`, as an opaque `TSLanguage *`.
    let grammar: @Sendable () -> OpaquePointer?

    public static func == (lhs: CodeLanguage, rhs: CodeLanguage) -> Bool { lhs.name == rhs.name }
    public func hash(into hasher: inout Hasher) { hasher.combine(name) }

    static let swift = CodeLanguage(name: "swift", queries: ["swift"]) { tree_sitter_swift() }
    static let go = CodeLanguage(name: "go", queries: ["go"]) { tree_sitter_go() }
    static let goMod = CodeLanguage(name: "gomod", queries: ["gomod"]) { tree_sitter_gomod() }
    static let python = CodeLanguage(name: "python", queries: ["python"]) { tree_sitter_python() }
    static let javascript = CodeLanguage(name: "javascript", queries: ["javascript", "jsx"]) {
        tree_sitter_javascript()
    }
    static let typescript = CodeLanguage(name: "typescript", queries: ["typescript", "javascript"]) {
        tree_sitter_typescript()
    }
    static let tsx = CodeLanguage(name: "tsx", queries: ["typescript", "javascript", "jsx"]) { tree_sitter_tsx() }
    static let json = CodeLanguage(name: "json", queries: ["json"]) { tree_sitter_json() }
    static let yaml = CodeLanguage(name: "yaml", queries: ["yaml"]) { tree_sitter_yaml() }
    static let toml = CodeLanguage(name: "toml", queries: ["toml"]) { tree_sitter_toml() }
    static let bash = CodeLanguage(name: "bash", queries: ["bash"]) { tree_sitter_bash() }
    static let html = CodeLanguage(name: "html", queries: ["html"]) { tree_sitter_html() }
    static let css = CodeLanguage(name: "css", queries: ["css"]) { tree_sitter_css() }
    static let markdown = CodeLanguage(name: "markdown", queries: ["markdown"]) { tree_sitter_markdown() }
    static let sql = CodeLanguage(name: "sql", queries: ["sql"]) { tree_sitter_sql() }
    static let dockerfile = CodeLanguage(name: "dockerfile", queries: ["dockerfile"]) { tree_sitter_dockerfile() }
    static let c = CodeLanguage(name: "c", queries: ["c"]) { tree_sitter_c() }
    static let rust = CodeLanguage(name: "rust", queries: ["rust"]) { tree_sitter_rust() }

    public static let all: [CodeLanguage] = [
        swift, go, goMod, python, javascript, typescript, tsx, json, yaml, toml, bash, html, css, markdown, sql,
        dockerfile, c, rust,
    ]

    /// By file extension, lowercased.
    static let byExtension: [String: CodeLanguage] = [
        "swift": swift, "go": go, "py": python, "pyi": python, "pyw": python,
        "js": javascript, "mjs": javascript, "cjs": javascript, "jsx": javascript,
        "ts": typescript, "mts": typescript, "cts": typescript, "tsx": tsx,
        "json": json, "jsonc": json, "yml": yaml, "yaml": yaml, "toml": toml,
        "sh": bash, "bash": bash, "zsh": bash, "html": html, "htm": html, "css": css,
        "md": markdown, "markdown": markdown, "sql": sql, "dockerfile": dockerfile,
        "c": c, "h": c, "rs": rust,
    ]

    /// By whole file name, for files without a telling extension.
    static let byName: [String: CodeLanguage] = [
        "Dockerfile": dockerfile, "Containerfile": dockerfile, "go.mod": goMod, "go.work": goMod,
        ".bashrc": bash, ".bash_profile": bash, ".profile": bash, ".zshrc": bash, "PKGBUILD": bash,
        "Cargo.lock": toml, "Pipfile": toml,
    ]

    /// By the program a `#!` line runs.
    static let byInterpreter: [String: CodeLanguage] = [
        "sh": bash, "bash": bash, "zsh": bash, "dash": bash, "python": python, "python3": python,
        "node": javascript, "swift": swift,
    ]

    /// The language for a file, from its name, or failing that its `#!`
    /// line. Nil for anything lnxbenchd doesn't color.
    public static func detect(path: String, text: String? = nil) -> CodeLanguage? {
        let name = (path as NSString).lastPathComponent
        if let language = byName[name] { return language }
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty, let language = byExtension[ext] { return language }
        if name.hasPrefix("Dockerfile.") || name.hasSuffix(".Dockerfile") { return dockerfile }
        guard let text, text.hasPrefix("#!") else { return nil }
        return interpreter(of: text.prefix { $0 != "\n" }).flatMap { byInterpreter[$0] }
    }

    /// The program in a `#!` line: its last path part, or what `env` runs
    /// (skipping env's options), without a version number ("python3.12" is
    /// "python3").
    static func interpreter(of line: Substring) -> String? {
        var words = line.dropFirst(2).split(whereSeparator: \.isWhitespace).map(String.init)
        guard var program = words.first.map({ ($0 as NSString).lastPathComponent }) else { return nil }
        if program == "env" {
            words.removeFirst()
            guard let next = words.first(where: { !$0.hasPrefix("-") && !$0.contains("=") }) else { return nil }
            program = (next as NSString).lastPathComponent
        }
        if let dot = program.firstIndex(of: ".") { program = String(program[..<dot]) }
        return program
    }
}
