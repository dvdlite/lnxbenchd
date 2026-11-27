import Foundation
import Testing
@testable import BenchServer

// From upstream's BenchTests/ClaudeReadersGoldenTests.swift
// (`theSubagentsOfASession`). lnxbenchd: `read(transcript:since:)` in place of
// `update` with a completion. The golden is upstream's, unchanged.
struct ClaudeSubagentsGoldenTests {
    @Test func theSubagentsOfASession() async throws {
        let reader = AgentReader()
        let transcript = Golden.fixtures.appendingPathComponent("claude/tools.jsonl").path
        let agents = reader.read(transcript: transcript, since: nil)
        let rows = agents.map {
            "\($0.toolUseID) | \($0.description) | \($0.type ?? "-") | finished \($0.isFinished) | \($0.steps) steps | \($0.action ?? "-")"
        }
        try Golden.check(rows.joined(separator: "\n") + "\n", "claude/tools.agents.txt")
    }
}
