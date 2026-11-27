// Ported from upstream Workbench's Bench/Views/SyntaxColors.swift (MIT,
// © 2026 Matt Birchler; Licenses/workbench.txt), at a8a4038: the parts that find
// what to color, without AppKit. Changes: an actor instead of a serial
// queue; lnxbenchd's `CodeLanguage` table instead of CodeEditLanguages; no
// drawing (clients color by `CodeKind`). See Sources/BenchServer/Upstream/UPSTREAM.md.

import BenchCore
import Foundation
import SwiftTreeSitter

/// Colored code for clients' file and diff views. tree-sitter parses the
/// text with the grammar for the file's language, and its highlight queries
/// say what each piece is: a keyword, a string, a comment.
public actor SyntaxColors {
    public static let shared = SyntaxColors()

    struct Span: Sendable, Equatable {
        var range: NSRange
        var kind: CodeKind
    }

    /// Bigger files stay plain: parsing them would take too long to be worth it.
    static let maxLength = 1_000_000

    /// Highlight queries by language, built once (nil when one doesn't compile).
    private var queries: [String: Query?] = [:]

    public init() {}

    // MARK: For clients

    /// Spans as runs for a client, over a file's text. Nil for a language
    /// without a grammar here, or text too big to parse.
    public func runs(in text: String, path: String) -> [CodeRun]? {
        parse(text, path: path)?.map { CodeRun(start: $0.range.location, length: $0.range.length, kind: $0.kind) }
    }

    /// A diff's lines with what to color in each. Lines come back unchanged
    /// for a language with no grammar here.
    public func colored(_ lines: [DiffLine], path: String) -> [DiffLine] {
        let layout = DiffLayout(lines: lines)
        guard let spans = parseDiff(layout, path: path) else { return lines }
        let runs = layout.runsByLine(spans.map { CodeRun(start: $0.range.location, length: $0.range.length, kind: $0.kind) })
        var result = lines
        for index in result.indices where !runs[index].isEmpty { result[index].code = runs[index] }
        return result
    }

    /// Languages whose grammar or highlight query doesn't load, for
    /// `lnxbenchd doctor` (a release binary can't run the tests).
    public func brokenLanguages() -> [String] {
        CodeLanguage.all.filter { $0.grammar() == nil || query(for: $0) == nil }.map(\.name)
    }

    // MARK: Finding spans

    func parse(_ text: String, path: String) -> [Span]? {
        let length = (text as NSString).length
        guard length > 0, length <= Self.maxLength,
            let language = CodeLanguage.detect(path: path, text: String(text.prefix(256))),
            let pointer = language.grammar(), let query = query(for: language)
        else { return nil }
        let grammar = Language(language: pointer)
        let parser = Parser()
        guard (try? parser.setLanguage(grammar)) != nil, let tree = parser.parse(text) else { return nil }
        return query.execute(in: tree)
            .resolve(with: .init(string: text))
            .highlights()
            .compactMap { highlight in Self.kind(for: highlight.name).map { Span(range: highlight.range, kind: $0) } }
    }

    /// The language's highlight query: its own, then the one it builds on.
    func query(for language: CodeLanguage) -> Query? {
        if let cached = queries[language.name] { return cached }
        let source = language.queries.compactMap { Queries.highlights[$0] }.joined(separator: "\n")
        let query =
            source.isEmpty ? nil : language.grammar().flatMap { try? Query(language: Language(language: $0), data: Data(source.utf8)) }
        queries[language.name] = query
        return query
    }

    /// The old and new versions are parsed apart, so each reads as real
    /// code: context and added lines are the new file, context and removed
    /// lines the old one. Context lines take the new file's colors.
    /// `lines` keeps it to part of the diff: one file's lines out of several.
    func parseDiff(_ layout: DiffLayout, path: String, lines: Range<Int>? = nil) -> [Span]? {
        let source = layout.text as NSString
        // One side of the diff as its own text, with where each of its
        // lines came from in the diff.
        struct Side {
            var text = ""
            var lines: [(diff: NSRange, offset: Int, keep: Bool)] = []
        }
        var new = Side(), old = Side()
        for (index, range) in layout.ranges.enumerated() where lines?.contains(index) ?? true {
            let kind = layout.kinds[index]
            let line = source.substring(with: range)
            if kind == .context || kind == .added {
                new.lines.append((range, (new.text as NSString).length, true))
                new.text += line + "\n"
            }
            if kind == .context || kind == .removed {
                old.lines.append((range, (old.text as NSString).length, kind == .removed))
                old.text += line + "\n"
            }
        }
        var result: [Span] = []
        var known = false
        for side in [new, old] where !side.lines.isEmpty {
            guard let spans = parse(side.text, path: path) else { continue }
            known = true
            // Each span, cut at line ends and moved to its place in the diff.
            for span in spans {
                for line in side.lines where line.keep {
                    let start = max(span.range.location, line.offset)
                    let end = min(NSMaxRange(span.range), line.offset + line.diff.length)
                    guard end > start else { continue }
                    result.append(
                        Span(range: NSRange(location: line.diff.location + start - line.offset, length: end - start), kind: span.kind))
                }
            }
        }
        return known ? result : nil
    }

    /// What a highlight query's capture name ("keyword.function",
    /// "string.special") is, for coloring. Names that aren't worth a color,
    /// like variables and punctuation, stay in the text color.
    static func kind(for name: String) -> CodeKind? {
        let head = name.split(separator: ".").first.map(String.init) ?? name
        switch head {
        case "keyword", "include", "conditional", "repeat", "exception", "storageclass":
            return .keyword
        case "string", "character", "escape":
            return .string
        case "comment":
            return .comment
        case "number", "float", "boolean":
            return .number
        case "function", "method":
            return name.contains("builtin") ? .builtin : .function
        case "type", "constructor", "namespace", "module":
            return .type
        case "tag":
            return .tag
        case "constant":
            return name.contains("builtin") ? .number : nil
        case "variable":
            return name.contains("builtin") ? .builtin : nil
        default:
            return nil
        }
    }
}
