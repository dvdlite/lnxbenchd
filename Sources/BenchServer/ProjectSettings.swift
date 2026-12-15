import BenchCore
import Foundation

/// What the Mac's project menu sets that doesn't belong in `config.toml`:
/// which projects keep their notifications off the phone, which worktrees
/// made outside Workbench are hidden from the sidebar, and where each
/// project sits in it (pinned, Active, Recent, Inactive; D-017). Kept in
/// `project-settings.json` in the state directory, by project path.
public final class ProjectSettings: Sendable {
    struct Saved: Codable, Equatable {
        /// Projects whose notifications don't go to the phone. Every
        /// project sends them unless it's here (D-014).
        var quiet: [String] = []
        /// Worktree folders hidden from under each project, by its path.
        var hiddenWorktrees: [String: [String]] = [:]
        /// Projects pinned to the top, in your order.
        var pins: [String] = []
        /// When you last used each project from a client: a tab started
        /// or resumed there. Claude Code's own history counts too, but
        /// is read each time rather than kept.
        var lastUsed: [String: Date] = [:]
        /// When you moved a project to Inactive. It stays there until
        /// it's used again.
        var dismissed: [String: Date] = [:]
        /// When each project last came into Active, which Active sorts by.
        var activeSince: [String: Date] = [:]

        init() {}

        /// A file from an older lnxbenchd lacks the newer fields.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            quiet = try c.decodeIfPresent([String].self, forKey: .quiet) ?? []
            hiddenWorktrees = try c.decodeIfPresent([String: [String]].self, forKey: .hiddenWorktrees) ?? [:]
            pins = try c.decodeIfPresent([String].self, forKey: .pins) ?? []
            lastUsed = try c.decodeIfPresent([String: Date].self, forKey: .lastUsed) ?? [:]
            dismissed = try c.decodeIfPresent([String: Date].self, forKey: .dismissed) ?? [:]
            activeSince = try c.decodeIfPresent([String: Date].self, forKey: .activeSince) ?? [:]
        }
    }

    let file: URL?
    private let saved: Shared<Saved>

    /// `stateDirectory` nil keeps them in memory only.
    public init(stateDirectory: URL?) {
        file = stateDirectory?.appendingPathComponent("project-settings.json")
        let read = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        saved = Shared(read ?? Saved())
    }

    // MARK: Phone notifications

    public func notifiesPhone(_ projectPath: String) -> Bool {
        saved.withLock { !$0.quiet.contains(projectPath) }
    }

    public func setNotifiesPhone(_ projectPath: String, _ isOn: Bool) {
        change { saved in
            saved.quiet.removeAll { $0 == projectPath }
            if !isOn { saved.quiet.append(projectPath) }
        }
    }

    // MARK: Hidden worktrees

    public func hiddenWorktrees(of projectPath: String) -> [String] {
        saved.withLock { $0.hiddenWorktrees[projectPath] ?? [] }
    }

    func hide(_ worktreePath: String, under projectPath: String) {
        change { saved in
            var hidden = saved.hiddenWorktrees[projectPath] ?? []
            guard !hidden.contains(worktreePath) else { return }
            hidden.append(worktreePath)
            saved.hiddenWorktrees[projectPath] = hidden
        }
    }

    func showHiddenWorktrees(of projectPath: String) {
        change { $0.hiddenWorktrees[projectPath] = nil }
    }

    /// Forgets hidden worktrees git no longer lists, so one made later in
    /// the same place shows up. After upstream's `AppStore.syncWorktrees`.
    func keepHidden(under projectPath: String, onlyOf listed: [WorktreeList.Entry]) {
        let there = Set(listed.map { WorktreeList.resolved($0.path) })
        change { saved in
            guard let hidden = saved.hiddenWorktrees[projectPath] else { return }
            let still = hidden.filter { there.contains(WorktreeList.resolved($0)) }
            saved.hiddenWorktrees[projectPath] = still.isEmpty ? nil : still
        }
    }

    // MARK: Pinned, Active, Recent, Inactive

    /// The Mac's sidebar sections for a project, after upstream's
    /// `AppStore.section(of:)`. Pinned always wins; moving a project to
    /// Inactive holds until it's used again; Claude working or waiting
    /// there counts as Active; otherwise when it was last used decides.
    /// `history` is when Claude Code last wrote a transcript there.
    func section(
        of projectPath: String, busy: Bool, history: Date?, now: Date = .now,
        times: SidebarTimes = .standard
    ) -> CompanionSection {
        saved.withLock { saved in
            if saved.pins.contains(projectPath) { return .pinned }
            let used = [saved.lastUsed[projectPath], history].compactMap { $0 }.max()
            if let gone = saved.dismissed[projectPath], gone >= (used ?? .distantPast) { return .inactive }
            if busy { return .active }
            guard let used else { return .inactive }
            let age = now.timeIntervalSince(used)
            if age < times.active { return .active }
            if age < times.inactiveAfter { return .recent }
            return .inactive
        }
    }

    /// Pinned projects, in your order.
    func pins() -> [String] { saved.withLock { $0.pins } }

    /// When a project was last used, from a client or Claude Code's history.
    func lastUsed(_ projectPath: String, history: Date?) -> Date? {
        saved.withLock { [$0.lastUsed[projectPath], history].compactMap { $0 }.max() }
    }

    /// When a project came into Active, for its place there.
    func arrival(_ projectPath: String, history: Date?) -> Date {
        saved.withLock { $0.activeSince[projectPath] } ?? lastUsed(projectPath, history: history) ?? .distantPast
    }

    /// Pin or unpin. Pinning brings a project back from Inactive.
    func setPinned(_ projectPath: String, _ isOn: Bool) {
        change { saved in
            if isOn {
                guard !saved.pins.contains(projectPath) else { return }
                saved.dismissed[projectPath] = nil
                saved.pins.append(projectPath)
            } else {
                saved.pins.removeAll { $0 == projectPath }
            }
        }
    }

    /// Make Active brings a project back as if just used; Move to Inactive
    /// puts it away (unpinning it) until it's used again. Unlike the Mac,
    /// its tabs stay open (D-017).
    func setActive(_ projectPath: String, _ isOn: Bool, now: Date = .now) {
        change { saved in
            if isOn {
                saved.dismissed[projectPath] = nil
                saved.lastUsed[projectPath] = now
                saved.activeSince[projectPath] = now
            } else {
                saved.pins.removeAll { $0 == projectPath }
                saved.dismissed[projectPath] = now
            }
        }
    }

    /// Notes that a project was used, which brings it into Active, or
    /// keeps it there in its place. After upstream's `noteUse`.
    func noteUse(_ projectPath: String, now: Date = .now, times: SidebarTimes = .standard) {
        change { saved in
            let used = saved.lastUsed[projectPath]
            let wasActive: Bool = {
                guard let used, now.timeIntervalSince(used) < times.active else { return false }
                if let gone = saved.dismissed[projectPath], gone >= used { return false }
                return true
            }()
            if !wasActive || saved.activeSince[projectPath] == nil { saved.activeSince[projectPath] = now }
            saved.lastUsed[projectPath] = now
        }
    }

    /// Pinned projects in a new order, from a client dragging them. Only
    /// pinned projects keep an order of their own, as on the Mac, so the
    /// rest of the list is ignored.
    func reorderPins(_ projectPaths: [String]) {
        change { saved in
            let reordered = projectPaths.filter { saved.pins.contains($0) }
            if reordered.count == saved.pins.count { saved.pins = reordered }
        }
    }

    /// A project taken out of lnxbenchd leaves nothing behind here.
    func forget(_ projectPath: String) {
        change { saved in
            saved.quiet.removeAll { $0 == projectPath }
            saved.hiddenWorktrees[projectPath] = nil
            saved.pins.removeAll { $0 == projectPath }
            saved.lastUsed[projectPath] = nil
            saved.dismissed[projectPath] = nil
            saved.activeSince[projectPath] = nil
        }
    }

    // MARK: Saving

    private func change(_ body: (inout Saved) -> Void) {
        let (changed, now) = saved.withLock { saved -> (Bool, Saved) in
            let before = saved
            body(&saved)
            return (saved != before, saved)
        }
        guard changed, let file, let data = try? JSONEncoder().encode(now) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
