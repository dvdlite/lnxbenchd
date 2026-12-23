import Foundation
import Testing
@testable import BenchCore

struct MarkdownPlainTests {
    @Test func marksGoAndTheWordsStay() {
        let reply = "The fix is live. [#251](https://github.com/a/b/pull/251) passed CI.\n\n- **Full articles are fixed:** I ran `extract()`.\n- Done"
        #expect(MarkdownPlain.line(reply) == "The fix is live. #251 passed CI. • Full articles are fixed: I ran extract(). • Done")
        #expect(MarkdownPlain.line("## Summary\nFixed it.\n1. One\n2. Two") == "Summary: Fixed it. 1. One 2. Two")
    }

    @Test func plainWordsAreLeftAlone() {
        for text in ["No response requested.", "Renamed snake_case_name in ~/a and ~/b", "Did 2 * 3 * 4 come out right?"] {
            #expect(MarkdownPlain.line(text) == text)
        }
    }

    /// The limit counts the words, not the addresses behind them.
    @Test func cutsAfterTheMarksAreGone() {
        let link = "[here](https://example.com/\(String(repeating: "x", count: 300)))"
        #expect(MarkdownPlain.line("Look \(link) now", limit: 220) == "Look here now")
        let long = MarkdownPlain.line(String(repeating: "**word** ", count: 100), limit: 220)
        #expect(long.count == 220 && long.hasSuffix("…") && !long.contains("*"))
    }

    @Test func aTableAloneStillSaysSomething() {
        #expect(!MarkdownPlain.line("| a |\n|---|\n| b |").isEmpty)
    }

    /// The summary is plain now, so the link comes from the reply itself.
    @Test func theReplysMarkdownReachesOtherDevices() throws {
        var session = CompanionSession(id: UUID(), title: "Claude", activity: .done, summary: "Opened #12.")
        session.closing = "Opened [#12](https://github.com/a/b/pull/12)."
        let read = try JSONDecoder().decode(CompanionSession.self, from: JSONEncoder().encode(session))
        #expect(read.closing == session.closing)
        #expect(ChangesActionRun.pullRequestURL(in: read.closing)?.absoluteString == "https://github.com/a/b/pull/12")
    }
}

/// lnxbenchd: Linux has no Markdown parser for AttributedString, so
/// MarkdownText.parseInline keeps a line's words its own way.
@Suite struct MarkdownPlainWordsTests {
    @Test func linksCodeAndEmphasisKeepTheirWords() {
        #expect(MarkdownText.plainWords("See [the docs](https://example.com) and `swift build`") == "See the docs and swift build")
        #expect(MarkdownText.plainWords("**Done**, _mostly_; ~~gone~~") == "Done, mostly; gone")
        #expect(MarkdownText.plainWords("snake_case and 2 * 3 and ~5 to ~10") == "snake_case and 2 * 3 and ~5 to ~10")
        #expect(MarkdownText.plainWords(#"a \*star\* and <https://example.com>"#) == "a *star* and https://example.com")
        #expect(MarkdownText.plainWords("``code with ` inside``") == "code with ` inside")
    }
}
