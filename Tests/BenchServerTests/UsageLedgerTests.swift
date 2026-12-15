import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// Token use priced at API rates, from Claude Code's transcripts.
struct UsageLedgerTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("BenchCoreTests/Fixtures")

    @Test func aRecordedSessionIsPricedAndSaved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("claude/projects/-srv-example")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("claude/tools.jsonl"), to: folder.appendingPathComponent("s1.jsonl"))
        let state = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)

        let ledger = UsageLedger(stateDirectory: state, claudeHome: root.appendingPathComponent("claude"))
        #expect(await ledger.companionUsage() == nil)
        await ledger.refresh()
        let now = ISO8601DateFormatter().date(from: "2026-11-25T12:00:00Z")!
        let usage = try #require(await ledger.companionUsage(now: now))
        #expect(usage.days.count == 30)
        let day = try #require(usage.days.first { $0.tokens > 0 })
        #expect(day.total > 0)
        #expect(!usage.models.isEmpty)
        #expect(usage.models.allSatisfy { $0.cost > 0 && $0.tokens > 0 })

        // Saved: a new ledger has the same totals before reading anything.
        let again = UsageLedger(stateDirectory: state, claudeHome: root.appendingPathComponent("nowhere"))
        #expect(await again.cost(since: .distantPast) == (await ledger.cost(since: .distantPast)))
    }

    @Test func pricesAndFamilies() {
        let tally = UsageLedger.tally(usage: ["input_tokens": 1_000_000, "output_tokens": 1_000_000], model: "claude-opus-5-5")
        #expect(tally.cost == 24)
        #expect(ModelFamily(model: "claude-fable-5-2").name == "Fable")
        #expect(ModelFamily(model: "claude-haiku-5-5").name == "Haiku")
    }
}
