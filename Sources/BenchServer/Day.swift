import BenchCore
import Foundation

extension Server {
    /// The day's agent work across every project, as a client draws it
    /// (`ClientMessage.day`): today (0) or up to a week back. After
    /// upstream's `DayActivity.companionDay`, on lnxbenchd's projects and
    /// tabs. Agents' worktrees that are gone aren't listed (the Mac keeps
    /// closed ones). Today's has the cost at API prices, from the Usage
    /// page's ledger, as of its last read.
    func companionDay(daysBack: Int, now: Date = .now) async -> CompanionDay {
        let back = min(max(daysBack, 0), 7)
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -back, to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86400)
        let snapshot = await projects.snapshot()
        let live = back == 0 ? await sessions.liveStates() : [:]
        let to = min(end, now)
        let days = await dayReader.read(
            sources: snapshot.projects.map { DaySource(id: $0.id, path: $0.path) }, claudeHome: sessions.claudeHome,
            from: start, to: to, now: now, live: live, logged: sessions.waitLog.spans(from: start, to: to))
        let worked = snapshot.projects.filter { days[$0.id] != nil }
        let rows = worked.compactMap { project -> CompanionDay.Row? in
            guard let day = days[project.id] else { return nil }
            return CompanionDay.Row(
                name: project.isWorktree ? (project.branch ?? project.name) : project.name, day: day,
                isWorking: back == 0 && project.activity == .working, isWaiting: back == 0 && project.activity == .waiting,
                isClosed: false)
        }
        let cost = back == 0 ? await usage.cost(since: start) : 0
        return CompanionDay(
            daysBack: back, start: start, readAt: now, rows: rows, cost: cost >= 0.01 ? cost : nil,
            projectCount: Set(worked.map { $0.parentID ?? $0.id }).count)
    }
}
