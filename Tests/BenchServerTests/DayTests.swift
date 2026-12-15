import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// The day timeline: a recorded Claude session read back as a day of work.
struct DayTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("BenchCoreTests/Fixtures")

    @Test func aRecordedSessionIsADayOfWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-day-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = "/srv/example"
        let folder = SessionHistory.folder(forProject: project, claudeHome: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("claude/tools.jsonl"), to: folder.appendingPathComponent("s1.jsonl"))
        // The session ran on 2026-11-24 (UTC); its file says it was written then.
        let at = ISO8601DateFormatter().date(from: "2026-11-24T16:33:00Z")!
        try FileManager.default.setAttributes([.modificationDate: at], ofItemAtPath: folder.appendingPathComponent("s1.jsonl").path)
        let from = ISO8601DateFormatter().date(from: "2026-11-24T00:00:00Z")!
        let to = from.addingTimeInterval(86400)
        let id = Projects.id(for: project)
        let days = await DayReader().read(
            sources: [DaySource(id: id, path: project)], claudeHome: root, from: from, to: to, now: to, live: [:], logged: [:])
        let day = try #require(days[id])
        #expect(day.prompts.count == 1)
        #expect(day.workingTime > 10 && day.workingTime < 30)
        #expect(!day.finishes.isEmpty)
        // A day before it: nothing.
        let before = await DayReader().read(
            sources: [DaySource(id: id, path: project)], claudeHome: root, from: from - 86400, to: from, now: to, live: [:], logged: [:])
        #expect(before[id] == nil)
    }

    @Test func waitsOnAPermissionPromptAreLogged() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-waits-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = WaitLog(stateDirectory: folder)
        let tab = UUID(), project = UUID()
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        var asking = AgentDetails()
        asking.state = .waiting
        asking.questionAt = start
        asking.toolName = "Bash"
        #expect(asking.isAllowOrDeny)
        log.note(tab: tab, project: project, details: asking, now: start)
        // Answered a minute later.
        log.note(tab: tab, project: project, details: AgentDetails(), now: start + 60)
        let spans = WaitLog(stateDirectory: folder).spans(from: start - 3600, to: start + 3600)
        #expect(spans[project]?.count == 1)
        #expect(spans[project]?.first?.duration == 60)
        // Answered at once: nothing was held up.
        asking.questionAt = start + 100
        log.note(tab: tab, project: project, details: asking, now: start + 100)
        log.note(tab: tab, project: project, details: AgentDetails(), now: start + 102)
        #expect(WaitLog(stateDirectory: folder).spans(from: start - 3600, to: start + 3600)[project]?.count == 1)
    }
}
