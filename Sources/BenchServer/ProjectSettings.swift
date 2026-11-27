import BenchCore
import Foundation

/// What the Mac's project menu sets that doesn't belong in `config.toml`:
/// which projects keep their notifications off the phone, and which
/// worktrees made outside Workbench are hidden from the sidebar. Kept in
/// `project-settings.json` in the state directory, by project path.
public final class ProjectSettings: Sendable {
    struct Saved: Codable, Equatable {
        /// Projects whose notifications don't go to the phone. Every
        /// project sends them unless it's here (D-014).
        var quiet: [String] = []
        /// Worktree folders hidden from under each project, by its path.
        var hiddenWorktrees: [String: [String]] = [:]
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

    /// A project taken out of lnxbenchd leaves nothing behind here.
    func forget(_ projectPath: String) {
        change { saved in
            saved.quiet.removeAll { $0 == projectPath }
            saved.hiddenWorktrees[projectPath] = nil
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
