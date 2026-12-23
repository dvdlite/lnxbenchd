import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// The plan's usage from every tab's status line (after upstream's
/// `PlanUsageMonitor`): the session whose numbers changed last wins.
struct PlanUsageTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-plan-\(UUID().uuidString)")
    var file: URL { root.appendingPathComponent("claude-status.json") }

    func write(_ percent: Int, to path: URL, at date: Date) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"rate_limits":{"five_hour":{"used_percentage":\#(percent)}}}"#.utf8).write(to: path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
    }

    func fiveHour(_ usage: PlanUsage?) -> Int? {
        usage?.limits.first { $0.id == "five_hour" }.map { Int($0.percent) }
    }

    @Test func theSessionThatChangedLastWins() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let sessions = URL(fileURLWithPath: file.path + ".d")
        // An idle session still repeating an older, higher number.
        try write(74, to: sessions.appendingPathComponent("100"), at: now.addingTimeInterval(-3600))
        try write(12, to: sessions.appendingPathComponent("200"), at: now.addingTimeInterval(-60))
        // A write in progress is left alone.
        try write(99, to: sessions.appendingPathComponent("200.tmp"), at: now)
        #expect(fiveHour(Sessions.planUsage(statusFile: file, now: now)) == 12)
        // As new as the session that said it (to the file system's precision).
        let updated = try #require(Sessions.planUsage(statusFile: file, now: now)?.updated)
        #expect(abs(updated.timeIntervalSince(now.addingTimeInterval(-60))) < 1)

        // The shared file older tabs write only wins with more used.
        try write(10, to: file, at: now)
        #expect(fiveHour(Sessions.planUsage(statusFile: file, now: now)) == 12)
        try write(15, to: file, at: now)
        #expect(fiveHour(Sessions.planUsage(statusFile: file, now: now)) == 15)
    }

    @Test func endedSessionsFilesGoAfterAWeek() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let old = URL(fileURLWithPath: file.path + ".d/300")
        try write(50, to: old, at: now.addingTimeInterval(-9 * 86400))
        #expect(Sessions.planUsage(statusFile: file, now: now) == nil)
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }
}
