import Foundation
import Testing
@testable import BenchServer

// From upstream's BenchTests/ClaudeReadersGoldenTests.swift
// (`thePastSessionsRow`). lnxbenchd: `SessionHistory.readClaude` directly, in
// place of `ClaudeTranscripts().pastSession`, which only calls it. The
// goldens are upstream's, unchanged.
struct ClaudePastSessionGoldenTests {
    @Test(arguments: ["tools", "interactive"])
    func thePastSessionsRow(session: String) throws {
        let file = Golden.fixtures.appendingPathComponent("claude/\(session).jsonl")
        let size = try #require(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let past = try #require(SessionHistory.readClaude(file, modified: Date(timeIntervalSince1970: 0), size: size))
        let text = """
            id: \(past.id)
            title: \(past.title ?? "(none)")
            first prompt: \(past.firstPrompt ?? "(none)")
            last prompt: \(past.lastPrompt ?? "(none)")
            branch: \(past.branch ?? "(none)")

            """
        try Golden.check(text, "claude/\(session).past-session.txt")
    }
}
