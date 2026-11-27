import Foundation
import Testing
@testable import BenchServer

// From upstream's BenchTests/ClaudeReadersGoldenTests.swift
// (`whatTheMetersAndChecklistRead`). lnxbenchd: `read(path:)` in place of
// `update` with a completion. The goldens are upstream's, unchanged.
struct ClaudeUsageGoldenTests {
    @Test(arguments: ["tools", "interactive"])
    func whatTheMetersAndChecklistRead(session: String) async throws {
        let reader = TranscriptUsageReader()
        let info = reader.read(path: Golden.fixtures.appendingPathComponent("claude/\(session).jsonl").path)
        var lines = [
            "model: \(info.model ?? "(none)")",
            "model id: \(info.usage?.model ?? "(none)")",
            "context tokens: \(info.usage?.contextTokens ?? -1)",
            "output tokens: \(info.usage?.outputTokens ?? -1)",
            "peak tokens: \(info.usage?.peakTokens ?? -1)",
            "effort: \(info.effort ?? "(none)")",
            "interrupted: \(info.interruptedAt != nil)",
            "note: \(info.note ?? "(none)")",
            "checklist:",
        ]
        lines += info.checklist.map { "  [\($0.status.rawValue)] \($0.title)" }
        lines.append("trail:")
        lines += info.trail.map { "  \($0.text)" }
        lines.append("edited files:")
        lines += info.editedFiles.keys.sorted().map { "  \($0)" }
        try Golden.check(lines.joined(separator: "\n") + "\n", "claude/\(session).usage.txt")
    }
}
