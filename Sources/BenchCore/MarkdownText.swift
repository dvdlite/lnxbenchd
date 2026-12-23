import Foundation

// lnxbenchd: the Markdown parser from upstream's UI/MarkdownText.swift
// (a SwiftUI view), without the view: `Block`, `blocks(in:)`, the
// pictures and tables on a line, and `parseInline` with no link color.
// MarkdownPlain and MarkdownLead read Markdown with it. See UPSTREAM.md.
public enum MarkdownText {
    public enum Block: Equatable, Sendable {
        case paragraph(String)
        case heading(level: Int, String)
        /// The code, and the language named on its opening fence (```swift).
        case code(String, language: String?)
        case bullet(level: Int, String)
        case numbered(level: Int, number: String, String)
        /// The quote's Markdown with its ">" markers taken off, so it can
        /// hold paragraphs, lists, and nested quotes.
        case quote(String)
        case rule
        case table(header: [String], rows: [[String]])
        /// A picture on a line of its own (`![alt](source)`). `source` is
        /// as written: a path, often relative to the agent's folder, or a
        /// web address.
        case image(alt: String, source: String)
    }

    /// lnxbenchd: Foundation on Linux has no Markdown parser for
    /// AttributedString, so this keeps a line's words its own way: a link's
    /// text, code without its backticks, emphasis and `~~` marks and
    /// backslash escapes gone. Plain words is all MarkdownPlain reads.
    nonisolated static func parseInline(_ line: String) -> AttributedString {
        AttributedString(plainWords(line))
    }

    /// lnxbenchd: see `parseInline`.
    nonisolated static func plainWords(_ line: String) -> String {
        let chars = Array(line)
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\" where i + 1 < chars.count && (chars[i + 1].isPunctuation || chars[i + 1].isSymbol):
                out.append(chars[i + 1])
                i += 2
            case "`":
                var ticks = 0
                while i + ticks < chars.count, chars[i + ticks] == "`" { ticks += 1 }
                let fence = String(repeating: "`", count: ticks)
                let rest = String(chars[(i + ticks)...])
                if let end = rest.range(of: fence) {
                    out += rest[..<end.lowerBound].trimmingCharacters(in: .whitespaces)
                    i += ticks + rest.distance(from: rest.startIndex, to: end.upperBound)
                } else {
                    out += fence
                    i += ticks
                }
            case "!" where i + 1 < chars.count && chars[i + 1] == "[":
                i += 1
            case "[":
                // [words](address) keeps its words.
                if let close = chars[(i + 1)...].firstIndex(of: "]"), close + 1 < chars.count, chars[close + 1] == "(",
                    let end = chars[(close + 2)...].firstIndex(of: ")")
                {
                    out += plainWords(String(chars[(i + 1)..<close]))
                    i = end + 1
                } else {
                    out.append(c)
                    i += 1
                }
            case "<":
                // <https://example.com> is the address.
                if let close = chars[(i + 1)...].firstIndex(of: ">"), String(chars[(i + 1)..<close]).contains(":"),
                    !chars[(i + 1)..<close].contains(" ")
                {
                    out += String(chars[(i + 1)..<close])
                    i = close + 1
                } else {
                    out.append(c)
                    i += 1
                }
            case "*", "_", "~":
                var run = 0
                while i + run < chars.count, chars[i + run] == c { run += 1 }
                // Inside a word (snake_case, 2*3) or a lone tilde it's text.
                let before = i > 0 ? chars[i - 1] : " "
                let after = i + run < chars.count ? chars[i + run] : " "
                let inWord = (before.isLetter || before.isNumber) && (after.isLetter || after.isNumber)
                if (c == "~" && run < 2) || (c == "_" && inWord) || (before.isWhitespace && after.isWhitespace) {
                    out += String(repeating: c, count: run)
                }
                i += run
            default:
                out.append(c)
                i += 1
            }
        }
        return out
    }

    /// Foundation's Markdown strikes through text between single tildes,
    /// so two home paths (`@~/a @~/b`) or two rough numbers (`~5 to ~10`)
    /// lose their tildes and get a line through them. Only `~~gone~~`
    /// strikes through here, as in Claude Code's own terminal. Code spans,
    /// `<autolinks>`, web addresses and characters already escaped are left
    /// as they are, since a backslash there would show (and in an address,
    /// end up in the link).
    nonisolated static func escapingLoneTildes(_ line: String) -> String {
        guard line.contains("~") else { return line }
        let chars = Array(line)
        var result = ""
        var index = 0
        while index < chars.count {
            let char = chars[index]
            switch char {
            case "\\":
                result.append(char)
                if index + 1 < chars.count { result.append(chars[index + 1]) }
                index += 2
            case "`":
                var run = 0
                while index + run < chars.count, chars[index + run] == "`" { run += 1 }
                // The span ends at the next run of exactly as many backticks.
                var end: Int?
                var look = index + run
                while look < chars.count {
                    if chars[look] == "`" {
                        var other = 0
                        while look + other < chars.count, chars[look + other] == "`" { other += 1 }
                        if other == run { end = look + other; break }
                        look += other
                    } else {
                        look += 1
                    }
                }
                let stop = end ?? index + run
                result.append(contentsOf: chars[index..<stop])
                index = stop
            case "<":
                var look = index + 1
                while look < chars.count, chars[look] != ">", !chars[look].isWhitespace, chars[look] != "<" { look += 1 }
                if look < chars.count, chars[look] == ">" {
                    result.append(contentsOf: chars[index...look])
                    index = look + 1
                } else {
                    result.append(char)
                    index += 1
                }
            case "~":
                let paired = (index > 0 && chars[index - 1] == "~") || (index + 1 < chars.count && chars[index + 1] == "~")
                result += paired || isInWebAddress(chars, at: index) ? "~" : "\\~"
                index += 1
            default:
                result.append(char)
                index += 1
            }
        }
        return result
    }

    /// Whether the character at `index` is part of a web address written
    /// out bare (`https://example.com/~me`), which Markdown links as it is.
    nonisolated private static func isInWebAddress(_ chars: [Character], at index: Int) -> Bool {
        var start = index
        while start > 0, !chars[start - 1].isWhitespace { start -= 1 }
        let before = String(chars[start..<index]).lowercased()
        // A loop, not a closure: a closure here is tied to the main actor,
        // and this runs wherever the text is parsed.
        for start in ["http://", "https://", "ftp://", "www."] where before.contains(start) { return true }
        return false
    }

    // MARK: Parsing

    /// The language on an opening fence: the first word after the backticks
    /// ("swift" from "```swift title=x"), or nil when there isn't one.
    nonisolated static func fenceLanguage(_ fence: String) -> String? {
        let info = fence.drop(while: { $0 == "`" }).trimmingCharacters(in: .whitespaces)
        guard let word = info.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," }).first else { return nil }
        // Pandoc writes it as "{.ts}".
        let language = word.trimmingCharacters(in: CharacterSet(charactersIn: "{}."))
        return language.isEmpty ? nil : language
    }

    nonisolated public static func blocks(in text: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: [String]?
        var language: String?
        var table: [[String]] = []
        var quote: [String]?

        func flushParagraph() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph = []
        }
        func flushTable() {
            if let header = table.first {
                let width = header.count
                let rows = table.dropFirst().map { row in
                    row.count >= width ? Array(row.prefix(width)) : row + Array(repeating: "", count: width - row.count)
                }
                blocks.append(.table(header: header, rows: Array(rows)))
            }
            table = []
        }
        func flushQuote() {
            if let lines = quote {
                let inner = lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
                if !inner.isEmpty { blocks.append(.quote(inner)) }
            }
            quote = nil
        }

        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if var open = code {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    blocks.append(.code(open.joined(separator: "\n"), language: language))
                    code = nil
                } else {
                    open.append(line)
                    code = open
                }
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Consecutive ">" lines are one quote, blank ">" lines and all.
            if trimmed.hasPrefix(">") {
                flushParagraph(); flushTable()
                var content = trimmed.dropFirst()
                if content.first == " " { content = content.dropFirst() }
                quote = (quote ?? []) + [String(content)]
                continue
            }
            flushQuote()
            let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            let level = min(indent / 2, 3)

            if trimmed.hasPrefix("```") {
                flushParagraph(); flushTable()
                code = []
                language = fenceLanguage(trimmed)
            } else if trimmed.hasPrefix("|"), trimmed.count > 1 {
                flushParagraph()
                if isTableSeparator(trimmed) { continue }
                table.append(tableCells(trimmed))
            } else if trimmed.isEmpty {
                flushParagraph(); flushTable()
            } else if let pictures = images(onLine: trimmed) {
                flushParagraph(); flushTable()
                blocks += pictures.map { .image(alt: $0.alt, source: $0.source) }
            } else if isRule(trimmed) {
                flushParagraph(); flushTable()
                blocks.append(.rule)
            } else if let hashes = trimmed.markdownHeadingHashes {
                flushParagraph(); flushTable()
                blocks.append(.heading(level: min(hashes, 3), trimmed.dropFirst(hashes).trimmingCharacters(in: .whitespaces)))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") || trimmed.hasPrefix("• ") {
                flushParagraph(); flushTable()
                blocks.append(.bullet(level: level, checkbox(String(trimmed.dropFirst(2)))))
            } else if let dot = trimmed.firstIndex(where: { $0 == "." || $0 == ")" }), !trimmed[..<dot].isEmpty,
                      trimmed[..<dot].allSatisfy(\.isNumber), trimmed[trimmed.index(after: dot)...].hasPrefix(" ") {
                flushParagraph(); flushTable()
                blocks.append(.numbered(level: level, number: String(trimmed[..<dot]),
                                        trimmed[trimmed.index(after: dot)...].trimmingCharacters(in: .whitespaces)))
            } else {
                flushTable()
                paragraph.append(trimmed)
            }
        }
        if let code { blocks.append(.code(code.joined(separator: "\n"), language: language)) }
        flushParagraph(); flushTable(); flushQuote()
        return blocks
    }

    /// "- [ ] thing" and "- [x] thing" as checkbox glyphs.
    /// The pictures on a line that holds nothing else, like
    /// `![Before and after](./build/compare.png)`. Nil when the line has
    /// anything besides pictures, since a picture in a sentence stays
    /// inline. A source with spaces can be wrapped in `<…>`, and a title
    /// after it (`"Like this"`) is dropped.
    nonisolated public static func images(onLine line: String) -> [(alt: String, source: String)]? {
        var rest = Substring(line)
        var found: [(alt: String, source: String)] = []
        while !rest.isEmpty {
            guard rest.hasPrefix("![") else { return nil }
            rest = rest.dropFirst(2)
            // The alt text ends at its matching "]".
            var depth = 0
            var altEnd: Substring.Index?
            var index = rest.startIndex
            while index < rest.endIndex {
                let char = rest[index]
                if char == "\\" { index = rest.index(after: index); if index < rest.endIndex { index = rest.index(after: index) }; continue }
                if char == "[" { depth += 1 } else if char == "]" {
                    if depth == 0 { altEnd = index; break }
                    depth -= 1
                }
                index = rest.index(after: index)
            }
            guard let altEnd else { return nil }
            let alt = String(rest[..<altEnd])
            rest = rest[rest.index(after: altEnd)...]
            guard rest.hasPrefix("(") else { return nil }
            rest = rest.dropFirst()
            var source: String
            if rest.hasPrefix("<") {
                guard let close = rest.firstIndex(of: ">") else { return nil }
                source = String(rest[rest.index(after: rest.startIndex)..<close])
                rest = rest[rest.index(after: close)...]
                guard let paren = rest.firstIndex(of: ")") else { return nil }
                rest = rest[rest.index(after: paren)...]
            } else {
                // Up to the ")" that closes it, allowing balanced ones inside.
                var depth = 0
                var end: Substring.Index?
                var index = rest.startIndex
                while index < rest.endIndex {
                    let char = rest[index]
                    if char == "(" { depth += 1 } else if char == ")" {
                        if depth == 0 { end = index; break }
                        depth -= 1
                    }
                    index = rest.index(after: index)
                }
                guard let end else { return nil }
                source = String(rest[..<end])
                rest = rest[rest.index(after: end)...]
                // A title after the source: `(path "Title")`.
                if let space = source.firstIndex(where: { $0 == " " }),
                   source[source.index(after: space)...].trimmingCharacters(in: .whitespaces).first.map({ $0 == "\"" || $0 == "'" }) == true {
                    source = String(source[..<space])
                }
            }
            source = source.trimmingCharacters(in: .whitespaces)
            guard !source.isEmpty else { return nil }
            found.append((alt, source))
            rest = rest.drop(while: { $0 == " " || $0 == "\t" })
        }
        return found.isEmpty ? nil : found
    }

    nonisolated private static func checkbox(_ text: String) -> String {
        if text.hasPrefix("[ ] ") { return "☐ " + text.dropFirst(4) }
        if text.lowercased().hasPrefix("[x] ") { return "☑ " + text.dropFirst(4) }
        return text
    }

    nonisolated private static func isRule(_ line: String) -> Bool {
        let bare = line.replacingOccurrences(of: " ", with: "")
        guard bare.count >= 3 else { return false }
        return bare.allSatisfy { $0 == "-" } || bare.allSatisfy { $0 == "*" } || bare.allSatisfy { $0 == "_" }
    }

    /// The "|---|:---:|" row under a table's header.
    nonisolated private static func isTableSeparator(_ line: String) -> Bool {
        let inner = line.trimmingCharacters(in: CharacterSet(charactersIn: "|")).replacingOccurrences(of: " ", with: "")
        guard inner.contains("-") else { return false }
        return inner.allSatisfy { "-:|".contains($0) }
    }

    /// A table written back out as Markdown, with its columns padded to
    /// line up so it reads well as plain text too. Pipes in a cell are
    /// escaped, and short rows get empty cells.
    public static func tableMarkdown(header: [String], rows: [[String]]) -> String {
        let count = max(header.count, rows.map(\.count).max() ?? 0)
        func cells(_ row: [String]) -> [String] {
            (0..<count).map { $0 < row.count ? row[$0].replacingOccurrences(of: "|", with: "\\|") : "" }
        }
        let all = [cells(header)] + rows.map(cells)
        let widths = (0..<count).map { column in max(3, all.map { $0[column].count }.max() ?? 0) }
        func line(_ row: [String]) -> String {
            "| " + row.enumerated().map { $1.padding(toLength: widths[$0], withPad: " ", startingAt: 0) }.joined(separator: " | ") + " |"
        }
        let rule = "| " + widths.map { String(repeating: "-", count: $0) }.joined(separator: " | ") + " |"
        return ([line(all[0]), rule] + all.dropFirst().map(line)).joined(separator: "\n")
    }

    /// Splits a "| a | b |" row into cells, honoring escaped pipes.
    /// Only "\|" is special here, as in GitHub's tables: it's a pipe in
    /// the cell, even inside code. Every other backslash stays, so code
    /// like `\n` or a path like C:\Users reads as written, and the cell's
    /// own Markdown handles any other escapes.
    nonisolated public static func tableCells(_ line: String) -> [String] {
        var cells: [String] = []
        var current = ""
        var inCode = false
        let chars = Array(line)
        var index = 0
        while index < chars.count {
            let char = chars[index]
            index += 1
            if char == "\\", index < chars.count, chars[index] == "|" {
                current.append("|")
                index += 1
            } else if char == "`" {
                inCode.toggle()
                current.append(char)
            } else if char == "|", !inCode {
                cells.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        cells.append(current)
        // The row starts and ends with a pipe, so the outer cells are empty.
        if cells.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { cells.removeFirst() }
        if cells.last?.trimmingCharacters(in: .whitespaces).isEmpty == true, cells.count > 1 { cells.removeLast() }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
