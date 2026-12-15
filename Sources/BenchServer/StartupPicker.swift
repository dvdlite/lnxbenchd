import BenchCore
import Foundation

/// A picker Claude Code shows in its terminal before the session starts,
/// read off the screen: options with the cursor (`❯`) on one of them, and
/// "Enter to …" (any case) on the last line. The driver knows the trust question by
/// its words; this is for the ones it doesn't know, so the app gets a
/// question card to answer instead of a pointer to tmux. Only asked while
/// no hook has run, when nothing else can be on screen.
enum StartupPicker {
    static func prompt(in screen: String) -> StartupPrompt? {
        let lines = screen.components(separatedBy: "\n").map { line in
            String(line.reversed().drop { $0.isWhitespace }.reversed())
        }
        guard let footer = lines.lastIndex(where: { !$0.isEmpty }),
            // Lowercase from Claude Code 2.1.341 on ("enter to confirm").
            lines[footer].trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("enter to ")
        else { return nil }
        guard let cursorLine = lines[..<footer].lastIndex(where: { textColumn(ofCursorLine: $0) != nil }),
            let column = textColumn(ofCursorLine: lines[cursorLine])
        else { return nil }

        // The options: lines whose text starts where the cursor line's
        // does. Lines indented further are the option above's description.
        var options: [(text: String, description: [String])] = []
        var cursor = 0
        var first = cursorLine
        while first > 0, kind(of: lines[first - 1], column: column) != nil { first -= 1 }
        var index = first
        while index < footer, let found = kind(of: lines[index], column: column) {
            switch found {
            case .option(let text):
                if index == cursorLine { cursor = options.count }
                options.append((text, []))
            case .description(let text):
                if !options.isEmpty { options[options.count - 1].description.append(text) }
            }
            index += 1
        }
        guard options.count >= 2, options.count <= 9, first <= cursorLine, index > cursorLine else { return nil }

        let question = CompanionQuestion(
            question: questionText(lines[..<first]),
            options: options.map { option in
                .init(
                    label: option.text.replacingOccurrences(of: #"^\d+\.\s+"#, with: "", options: .regularExpression),
                    description: option.description.isEmpty ? nil : option.description.joined(separator: " "))
            },
            allowsOther: false)
        let answers = options.indices.map { i in
            StartupPrompt.Answer(
                moves: Array(repeating: i > cursor ? TerminalKey.downArrow : .upArrow, count: abs(i - cursor)),
                picked: options[i].text)
        }
        return StartupPrompt(question: question, blocker: "is asking a question in its terminal", answers: answers)
    }

    /// Where the option's text starts on the line with the cursor, or nil
    /// when the line has no cursor at its start.
    static func textColumn(ofCursorLine line: String) -> Int? {
        let characters = Array(line)
        guard let mark = characters.firstIndex(where: { $0 != " " }), characters[mark] == "❯" || characters[mark] == "›" else {
            return nil
        }
        guard let text = characters[(mark + 1)...].firstIndex(where: { $0 != " " }), text > mark + 1 else { return nil }
        return text
    }

    enum Kind: Equatable {
        case option(String)
        case description(String)
    }

    /// An option (its text starts at `column`, after spaces or the
    /// cursor), a description under one (starts further in), or nil.
    static func kind(of line: String, column: Int) -> Kind? {
        let characters = Array(line)
        guard characters.count > column else { return nil }
        let before = characters[..<column]
        if before.allSatisfy({ $0 == " " || $0 == "❯" || $0 == "›" }), characters[column] != " " {
            return .option(String(characters[column...]))
        }
        if before.allSatisfy({ $0 == " " }) {
            return .description(String(characters[column...]).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    /// The words above the options, back to the rule Claude Code draws
    /// over its pickers: paragraphs kept, wrapped lines joined.
    static func questionText(_ above: ArraySlice<String>) -> String {
        let start = above.lastIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("───") }.map { $0 + 1 } ?? above.startIndex
        var paragraphs: [String] = []
        var current: [String] = []
        for line in above[start...] {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty {
                if !current.isEmpty { paragraphs.append(current.joined(separator: " ")) }
                current = []
            } else {
                current.append(text)
            }
        }
        if !current.isEmpty { paragraphs.append(current.joined(separator: " ")) }
        let text = paragraphs.suffix(6).joined(separator: "\n\n")
        return text.isEmpty ? "Claude Code is asking something in its terminal." : text
    }
}
