import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// Pinned, Active, Recent and Inactive, as the Mac's sidebar sorts them.
struct PlacementTests {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let hour: TimeInterval = 3600

    @Test func sectionsFollowWhenAProjectWasUsed() {
        let settings = ProjectSettings(stateDirectory: nil)
        #expect(settings.section(of: "/p", busy: false, history: nil, now: now) == .inactive)
        #expect(settings.section(of: "/p", busy: false, history: now - 2 * hour, now: now) == .active)
        #expect(settings.section(of: "/p", busy: false, history: now - 10 * hour, now: now) == .recent)
        #expect(settings.section(of: "/p", busy: false, history: now - 30 * hour, now: now) == .inactive)
        // Claude busy there counts as Active, however long ago it was used.
        #expect(settings.section(of: "/p", busy: true, history: now - 30 * hour, now: now) == .active)
    }

    @Test func movingToInactiveHoldsUntilUsedAgain() {
        let settings = ProjectSettings(stateDirectory: nil)
        settings.setPinned("/p", true)
        #expect(settings.section(of: "/p", busy: false, history: nil, now: now) == .pinned)
        settings.setActive("/p", false, now: now)
        // Unpinned, and Inactive even while busy.
        #expect(settings.pins().isEmpty)
        #expect(settings.section(of: "/p", busy: true, history: now - hour, now: now) == .inactive)
        // Used again after that: back in Active.
        #expect(settings.section(of: "/p", busy: false, history: now + 60, now: now + 120) == .active)
        settings.setActive("/q", true, now: now)
        #expect(settings.section(of: "/q", busy: false, history: nil, now: now + 60) == .active)
    }

    @Test func onlyPinnedProjectsTakeAnOrder() {
        let settings = ProjectSettings(stateDirectory: nil)
        settings.setPinned("/a", true)
        settings.setPinned("/b", true)
        settings.reorderPins(["/c", "/b", "/a"])
        #expect(settings.pins() == ["/b", "/a"])
        // A list that leaves a pinned project out changes nothing.
        settings.reorderPins(["/a"])
        #expect(settings.pins() == ["/b", "/a"])
    }

    @Test func theSidebarOrder() {
        func row(_ path: String) -> CompanionProject {
            CompanionProject(id: Projects.id(for: path), name: path, repoName: path, path: path, activity: .idle, sessions: [])
        }
        typealias Group = (rows: [CompanionProject], section: CompanionSection, key: Date, name: String, open: Bool)
        let groups: [Group] = [
            ([row("/zinc")], .inactive, .distantPast, "zinc", false),
            ([row("/old")], .recent, now - 10 * hour, "old", false),
            ([row("/new")], .active, now - hour, "new", false),
            ([row("/tabs")], .active, now - 3 * hour, "tabs", true),
            ([row("/apple")], .inactive, .distantPast, "apple", false),
            ([row("/second")], .pinned, .distantPast, "second", false),
            ([row("/first")], .pinned, .distantPast, "first", false),
            ([row("/older")], .recent, now - 20 * hour, "older", false),
        ]
        let order = Projects.ordered(groups, pins: ["/first", "/second"]).map { $0[0].path }
        #expect(order == ["/first", "/second", "/tabs", "/new", "/old", "/older", "/apple", "/zinc"])
    }

    @Test func anOlderSettingsFileStillReads() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-placement-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"quiet":["/q"],"hiddenWorktrees":{"/p":["/p-wt"]}}"#.utf8)
            .write(to: folder.appendingPathComponent("project-settings.json"))
        let settings = ProjectSettings(stateDirectory: folder)
        #expect(!settings.notifiesPhone("/q"))
        #expect(settings.hiddenWorktrees(of: "/p") == ["/p-wt"])
        settings.setPinned("/p", true)
        #expect(ProjectSettings(stateDirectory: folder).pins() == ["/p"])
        #expect(!ProjectSettings(stateDirectory: folder).notifiesPhone("/q"))
    }
}
