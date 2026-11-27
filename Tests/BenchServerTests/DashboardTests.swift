import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// The lock screen dashboard at each level, sent to a stand-in relay.
@Suite(.serialized) struct DashboardTests {
    static let token = String(repeating: "cd", count: 40)
    static let began = Date(timeIntervalSince1970: 1_795_000_000)

    func projects(waiting: Bool) -> [CompanionProject] {
        let working = CompanionSession(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, title: "Claude", activity: .working,
            action: "Running npm test with SECRET=1", since: Self.began)
        let asking = CompanionSession(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, title: "Claude",
            activity: waiting ? .waiting : .idle, question: "Claude needs your permission to rm -rf build")
        return [
            CompanionProject(id: UUID(), name: "App", repoName: "app", path: "/srv/app", activity: .working, sessions: [working, asking])
        ]
    }

    @Test func countsShowNoText() {
        let counts = Dashboards.state(for: projects(waiting: true), level: .counts)
        #expect(counts.rows.map(\.text) == ["Needs you", "Working"])
        #expect(counts.rows.map(\.project) == ["App", "App"])
        #expect(counts.waiting == 1 && counts.working == 1)
        let full = Dashboards.state(for: projects(waiting: true), level: .full)
        #expect(full.rows.map(\.text) == ["Claude needs your permission to rm -rf build", "Running npm test with SECRET=1"])
    }

    @Test func updatesGoToTheLiveActivity() async throws {
        try await PushTests().withRelay { url, relay in
            let dashboards = Dashboards(relay: PushRelay(url: url))
            await dashboards.register(token: Self.token, ended: false)
            let start = Date.now
            await dashboards.update(projects(waiting: false), level: .counts, now: start)
            #expect(relay.all.count == 1)
            let first = try #require(relay.all.first)
            #expect(first["topic"] as? String == "me.birchtree.BenchPhone.push-type.liveactivity")
            #expect(first["pushType"] as? String == "liveactivity")
            #expect(first["priority"] as? Int == 5)
            let aps = try #require((first["payload"] as? [String: Any])?["aps"] as? [String: Any])
            #expect(aps["event"] as? String == "update")
            let rows = try #require((aps["content-state"] as? [String: Any])?["rows"] as? [[String: Any]])
            #expect(rows.map { $0["text"] as? String } == ["Working"])
            // Nothing new: nothing sent.
            await dashboards.update(projects(waiting: false), level: .counts, now: start.addingTimeInterval(20))
            #expect(relay.all.count == 1)
            // Something starts waiting: at once, with an alert, at high priority.
            await dashboards.update(projects(waiting: true), level: .counts, now: start.addingTimeInterval(1))
            #expect(relay.all.count == 2)
            let second = relay.all[1]
            #expect(second["priority"] as? Int == 10)
            let alert = ((second["payload"] as? [String: Any])?["aps"] as? [String: Any])?["alert"] as? [String: Any]
            #expect(alert?["body"] as? String == "App: Needs you")
            // Off: nothing at all.
            await dashboards.update(projects(waiting: false), level: .off, now: start.addingTimeInterval(100))
            #expect(relay.all.count == 2)
            // Ended on the phone: forgotten.
            await dashboards.register(token: Self.token, ended: true)
            #expect(await dashboards.count == 0)
        }
    }

    @Test func theSettingIsEditedInPlace() throws {
        let withTable = "name = \"lab\"\n\n[[project]]\npath = \"/srv/a\"\n"
        let added = try ConfigEditing.setting("dashboard", to: "full", in: withTable)
        #expect(added == "name = \"lab\"\n\ndashboard = \"full\"\n\n[[project]]\npath = \"/srv/a\"\n")
        #expect(try Config.parse(Data(added.utf8)).dashboard == .full)
        let changed = try ConfigEditing.setting("dashboard", to: "off", in: added)
        #expect(changed == added.replacingOccurrences(of: "\"full\"", with: "\"off\""))
        #expect(try ConfigEditing.setting("dashboard", to: "counts", in: "name = \"x\"\n") == "name = \"x\"\ndashboard = \"counts\"\n")
        #expect(try Config.parse(Data()).dashboard == .counts)
        #expect(throws: ConfigError.self) { try Config.parse(Data("dashboard = \"loud\"\n".utf8)) }
    }
}
