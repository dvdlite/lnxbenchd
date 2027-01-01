import BenchCore
import Crypto
import Foundation
import Synchronization

/// The configured projects, as the sidebar snapshot the app decodes.
public struct Projects: Sendable {
    private let list: Shared<[Config.ProjectConfig]>
    public let sessions: Sessions?
    /// Agents on a branch, each under its configured project.
    public let worktrees: WorktreeStore
    /// Where the rows' uncommitted line counts come from; nil leaves them out.
    let repos: Repos?
    /// Phone notifications and hidden worktrees, from the project menu.
    public let settings: ProjectSettings
    /// The sidebar icons.
    public let icons: ProjectIcons
    /// Worktrees made outside Workbench, as last listed by git.
    private let external: Shared<[UUID: ExternalWorktree]>
    /// `git worktree list` for each project, read at most every few seconds.
    private let listed: Shared<[String: (read: Date, entries: [WorktreeList.Entry]?)]>
    /// When Claude Code last wrote a transcript in each folder, read at
    /// most every 30 s.
    private let worked: Shared<[String: (read: Date, at: Date?)]>
    /// Tab shortcuts from the config, and whether the dev button shows.
    private let shortcutConfig: Shared<(shortcuts: [Config.ShortcutConfig], devButton: Bool)>

    public init(
        _ projects: [Config.ProjectConfig], sessions: Sessions? = nil, worktrees: WorktreeStore = WorktreeStore(stateDirectory: nil),
        repos: Repos? = nil, settings: ProjectSettings = ProjectSettings(stateDirectory: nil), icons: ProjectIcons = ProjectIcons()
    ) {
        list = Shared(projects)
        self.sessions = sessions
        self.worktrees = worktrees
        self.repos = repos
        self.settings = settings
        self.icons = icons
        external = Shared([:])
        listed = Shared([:])
        worked = Shared([:])
        shortcutConfig = Shared(([], true))
    }

    /// Takes the shortcuts as the config file now says.
    public func setShortcuts(_ shortcuts: [Config.ShortcutConfig], devButton: Bool) {
        shortcutConfig.withLock { $0 = (shortcuts, devButton) }
    }

    /// The shortcuts for a project or worktree, by id.
    func shortcuts(for id: UUID) -> (path: String, list: [Shortcut])? {
        guard let folder = project(id), let root = root(of: id) else { return nil }
        let config = shortcutConfig.withLock { $0 }
        return (folder.path, Shortcut.list(for: folder.path, root: root, config: config.shortcuts, devButton: config.devButton))
    }

    private func companionShortcuts(_ path: String, root: Config.ProjectConfig) async -> [CompanionShortcut] {
        let config = shortcutConfig.withLock { $0 }
        let list = Shortcut.list(for: path, root: root, config: config.shortcuts, devButton: config.devButton)
        return await Shortcut.companion(list, in: path, sessions: sessions)
    }

    /// A worktree of a configured project that lnxbenchd didn't make: one
    /// made in a terminal, or by Claude Code. Shown under its project as on
    /// the Mac, which calls these external.
    public struct ExternalWorktree: Sendable, Equatable {
        public var path: String
        public var branch: String?
        public var parentPath: String
    }

    /// The configured projects right now.
    public var projects: [Config.ProjectConfig] { list.withLock { $0 } }

    /// Takes a new list, as the config file now says. Returns what was
    /// added and removed, by path.
    @discardableResult
    public func replace(with projects: [Config.ProjectConfig]) -> (added: [String], removed: [String]) {
        list.withLock { current in
            let before = Set(current.map(\.path)), after = Set(projects.map(\.path))
            current = projects
            return (projects.map(\.path).filter { !before.contains($0) }, before.subtracting(after).sorted())
        }
    }

    /// The project with this id: a configured one, or an agent's
    /// worktree under one (named for its branch).
    public func project(_ id: UUID) -> Config.ProjectConfig? {
        if let project = projects.first(where: { Self.id(for: $0.path) == id }) { return project }
        if let worktree = worktree(id) { return Config.ProjectConfig(path: worktree.path, name: worktree.branch) }
        return externalWorktree(id).map { Config.ProjectConfig(path: $0.path, name: $0.branch) }
    }

    /// The worktree made outside Workbench with this id, while it's shown.
    public func externalWorktree(_ id: UUID) -> ExternalWorktree? {
        let parents = Set(projects.map(\.path))
        return external.withLock { $0[id] }.flatMap { parents.contains($0.parentPath) ? $0 : nil }
    }

    /// The configured project a project or worktree id belongs to.
    public func root(of id: UUID) -> Config.ProjectConfig? {
        if let project = configured(id) { return project }
        let parent = worktree(id)?.parentPath ?? externalWorktree(id)?.parentPath
        return parent.flatMap { parent in projects.first { $0.path == parent } }
    }

    /// Every project and worktree in the sidebar, for their icons.
    public func everyFolder() -> [(id: UUID, path: String)] {
        let parents = Set(projects.map(\.path))
        return projects.map { (Self.id(for: $0.path), $0.path) }
            + worktrees.all.filter { parents.contains($0.parentPath) }.map { (Self.id(for: $0.path), $0.path) }
            + external.withLock { $0 }.values.filter { parents.contains($0.parentPath) }.map { (Self.id(for: $0.path), $0.path) }
    }

    /// Lets the next snapshot list a project's worktrees afresh.
    func relist(_ projectPath: String) {
        _ = listed.withLock { $0.removeValue(forKey: projectPath) }
    }

    /// The worktrees git lists for a project, at most every few seconds.
    private func worktreeList(_ path: String) async -> [WorktreeList.Entry]? {
        if let known = listed.withLock({ $0[path] }), Date.now.timeIntervalSince(known.read) < 5 { return known.entries }
        let text = await Git.run(["-C", path, "worktree", "list", "--porcelain"])
        let entries = text.map(WorktreeList.parse)
        listed.withLock { $0[path] = (.now, entries) }
        return entries
    }

    /// The worktrees under a project that lnxbenchd didn't make and that
    /// aren't hidden. After upstream's `AppStore.syncWorktrees`.
    private func externalWorktrees(of project: String, agentPaths: Set<String>) async -> [ExternalWorktree] {
        guard let entries = await worktreeList(project), WorktreeList.isMainWorktree(project, of: entries) else { return [] }
        settings.keepHidden(under: project, onlyOf: entries)
        let known = Set(projects.map(\.path)).union(agentPaths)
        return WorktreeList.importable(entries, known: known, hidden: Set(settings.hiddenWorktrees(of: project)))
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { ExternalWorktree(path: $0.path, branch: $0.branch, parentPath: project) }
    }

    /// The configured project with this id, not a worktree.
    public func configured(_ id: UUID) -> Config.ProjectConfig? {
        projects.first { Self.id(for: $0.path) == id }
    }

    /// The agent worktree with this id, while its project is configured.
    public func worktree(_ id: UUID) -> AgentWorktree? {
        let parents = Set(projects.map(\.path))
        return worktrees.all.first { Self.id(for: $0.path) == id && parents.contains($0.parentPath) }
    }

    /// When Claude Code last wrote a transcript for this folder: work done
    /// there in a terminal counts as using it, as the Mac reads Claude
    /// Code's history.
    func lastWorked(_ path: String) -> Date? {
        if let known = worked.withLock({ $0[path] }), Date.now.timeIntervalSince(known.read) < 30 { return known.at }
        var newest: Date?
        if let home = sessions?.claudeHome {
            let folder = SessionHistory.folder(forProject: path, claudeHome: home)
            let files =
                (try? FileManager.default.contentsOfDirectory(
                    at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.pathExtension == "jsonl" {
                guard let at = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
                if at > (newest ?? .distantPast) { newest = at }
            }
        }
        worked.withLock { $0[path] = (.now, newest) }
        return newest
    }

    /// Notes that a project (or a worktree under it) was used from a client.
    public func noteUse(_ id: UUID) {
        guard let root = root(of: id) else { return }
        settings.noteUse(root.path)
    }

    /// Pins or unpins a project, or moves it to Active or Inactive.
    public func pin(_ id: UUID, _ isOn: Bool) {
        guard let root = root(of: id) else { return }
        settings.setPinned(root.path, isOn)
    }

    public func setActive(_ id: UUID, _ isOn: Bool) {
        guard let root = root(of: id) else { return }
        settings.setActive(root.path, isOn)
    }

    /// The pinned projects in a client's new order.
    public func reorder(_ ids: [UUID]) {
        settings.reorderPins(ids.compactMap { configured($0)?.path })
    }

    /// The sidebar right now: each project with its branch and agent tabs.
    public func snapshot() async -> ProjectsSnapshot {
        await sessions?.refresh()
        // Each project with its worktrees, and where it sorts.
        var groups: [(rows: [CompanionProject], section: CompanionSection, key: Date, name: String, open: Bool)] = []
        let worktrees = worktrees.all
        var externals: [UUID: ExternalWorktree] = [:]
        for project in projects {
            var list: [CompanionProject] = []
            let folder = URL(fileURLWithPath: project.path).lastPathComponent
            let git = await Git.info(at: project.path)
            let repoName = git?.topLevel.map { URL(fileURLWithPath: $0).lastPathComponent } ?? folder
            let tabs = await sessions?.companionSessions(projectPath: project.path) ?? []
            let lines = git == nil ? nil : await uncommitted(project.path, tabs)
            let notifies = settings.notifiesPhone(project.path)
            let outside = git == nil ? [] : await externalWorktrees(of: project.path, agentPaths: Set(worktrees.map(\.path)))
            list.append(
                CompanionProject(
                    id: Self.id(for: project.path),
                    name: project.name ?? folder,
                    repoName: repoName,
                    path: project.path,
                    branch: git?.branch,
                    activity: Self.activity(of: tabs),
                    sessions: tabs,
                    defaultBranch: git == nil ? nil : await Git.defaultBranch(at: project.path),
                    shortcuts: await companionShortcuts(project.path, root: project),
                    isGit: git != nil,
                    hasCustomName: project.name != nil && project.name != folder,
                    hasCustomIcon: await icons.hasCustomIcon(project.path),
                    hasHiddenWorktrees: !settings.hiddenWorktrees(of: project.path).isEmpty,
                    notifiesPhone: notifies,
                    uncommittedAdditions: lines?.additions,
                    uncommittedDeletions: lines?.deletions,
                    servers: await sessions?.servers(projectPath: project.path)
                ))
            for worktree in worktrees where worktree.parentPath == project.path {
                let tabs = await sessions?.companionSessions(projectPath: worktree.path) ?? []
                let lines = await uncommitted(worktree.path, tabs)
                list.append(
                    CompanionProject(
                        id: Self.id(for: worktree.path),
                        name: worktree.branch,
                        repoName: repoName,
                        path: worktree.path,
                        branch: await Git.info(at: worktree.path)?.branch ?? worktree.branch,
                        parentID: Self.id(for: project.path),
                        activity: Self.activity(of: tabs),
                        sessions: tabs,
                        shortcuts: await companionShortcuts(worktree.path, root: project),
                        isGit: true,
                        notifiesPhone: notifies,
                        uncommittedAdditions: lines?.additions,
                        uncommittedDeletions: lines?.deletions,
                        servers: await sessions?.servers(projectPath: worktree.path)
                    ))
            }
            for worktree in outside {
                let id = Self.id(for: worktree.path)
                externals[id] = worktree
                let tabs = await sessions?.companionSessions(projectPath: worktree.path) ?? []
                let lines = await uncommitted(worktree.path, tabs)
                list.append(
                    CompanionProject(
                        id: id,
                        name: worktree.branch ?? URL(fileURLWithPath: worktree.path).lastPathComponent,
                        repoName: repoName,
                        path: worktree.path,
                        branch: worktree.branch,
                        parentID: Self.id(for: project.path),
                        isExternalWorktree: true,
                        activity: Self.activity(of: tabs),
                        sessions: tabs,
                        shortcuts: await companionShortcuts(worktree.path, root: project),
                        isGit: true,
                        notifiesPhone: notifies,
                        uncommittedAdditions: lines?.additions,
                        uncommittedDeletions: lines?.deletions,
                        servers: await sessions?.servers(projectPath: worktree.path)
                    ))
            }
            // Where it goes in the sidebar, from it and its worktrees.
            let folders = list.map(\.path)
            let history = folders.compactMap(lastWorked).max()
            let allTabs = list.flatMap(\.sessions)
            let busy = allTabs.contains { $0.activity == .working || $0.activity == .waiting }
            let section = settings.section(of: project.path, busy: busy, history: history)
            list[0].section = section
            list[0].isPinned = section == .pinned
            list[0].isActive = section != .inactive
            let key: Date =
                switch section {
                case .pinned, .inactive: .distantPast
                case .active: settings.arrival(project.path, history: history)
                case .recent: settings.lastUsed(project.path, history: history) ?? .distantPast
                }
            groups.append((list, section, key, list[0].name, !allTabs.isEmpty))
        }
        external.withLock { $0 = externals }
        return ProjectsSnapshot(
            projects: Self.ordered(groups, pins: settings.pins()).flatMap { $0 }, inactiveAfter: SidebarTimes.standard.inactiveAfter,
            agents: Self.agents)
    }

    /// The agents a new tab can run here: Claude only (D-007), with its
    /// models and effort levels, which an automation's sheet picks from.
    static let agents = [CompanionAgentOption(id: .claude, name: "Claude", symbol: "sparkle", catalog: .claude)]

    /// The Mac's sidebar order: pinned in your order, then Active (ones
    /// with tabs open first, then newest arrival), Recent (most recently
    /// used first), and Inactive by name. After upstream's `AppStore`
    /// `activeProjects`, `recentProjects` and `inactiveProjects`.
    static func ordered(
        _ groups: [(rows: [CompanionProject], section: CompanionSection, key: Date, name: String, open: Bool)], pins: [String]
    ) -> [[CompanionProject]] {
        let order: [CompanionSection] = [.pinned, .active, .recent, .inactive]
        return groups.sorted { a, b in
            let (sa, sb) = (order.firstIndex(of: a.section) ?? 0, order.firstIndex(of: b.section) ?? 0)
            if sa != sb { return sa < sb }
            switch a.section {
            case .pinned:
                return (pins.firstIndex(of: a.rows[0].path) ?? .max) < (pins.firstIndex(of: b.rows[0].path) ?? .max)
            case .active:
                if a.open != b.open { return a.open }
                return a.key > b.key
            case .recent:
                return a.key > b.key
            case .inactive:
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }.map(\.rows)
    }

    private func uncommitted(_ path: String, _ tabs: [CompanionSession]) async -> (additions: Int, deletions: Int)? {
        await repos?.uncommittedLines(path: path, working: tabs.contains { $0.activity == .working })
    }

    /// A project's activity from its tabs: waiting beats working beats done.
    static func activity(of tabs: [CompanionSession]) -> ActivityKind {
        for kind in [ActivityKind.waiting, .working, .done] where tabs.contains(where: { $0.activity == kind }) { return kind }
        return .idle
    }

    /// A project's id, the same on every run: a name-based UUID (version 8)
    /// from its path, so the app keeps its place across restarts. The salt
    /// keeps the project's old name (benchd) so ids survive the rename.
    public static func id(for path: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("benchd-project:\(path)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80  // version 8
        bytes[8] = (bytes[8] & 0x3F) | 0x80  // RFC 9562 variant
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            ))
    }
}

enum Git {
    struct Info: Sendable {
        var branch: String?
        var topLevel: String?
    }

    /// The branch and repository root, or nil when the folder isn't in a
    /// git repository (or git isn't installed).
    static func info(at path: String) async -> Info? {
        guard let topLevel = await run(["-C", path, "rev-parse", "--show-toplevel"]) else { return nil }
        // Also names the branch of a repository with no commits yet; nil
        // when HEAD is detached.
        let branch = await run(["-C", path, "symbolic-ref", "--short", "-q", "HEAD"])
        return Info(branch: branch, topLevel: topLevel)
    }

    /// The branch the remote's HEAD names, like "main" for "origin/main",
    /// so the apps can point out a project that's on another one. Nil
    /// without a remote HEAD; the apps then take main and master.
    static func defaultBranch(at path: String) async -> String? {
        await run(["-C", path, "symbolic-ref", "--short", "-q", "refs/remotes/origin/HEAD"])
            .map { NotableBranch.withoutRemote($0) }
    }

    /// Runs git and returns its trimmed output, or nil when it fails.
    static func run(_ arguments: [String]) async -> String? {
        let result = await Subprocess.run(["git"] + arguments)
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.status == 0 && !text.isEmpty ? text : nil
    }
}

/// A value shared between copies of a struct, behind a lock.
final class Shared<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>
    init(_ value: Value) { mutex = Mutex(value) }
    func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result { mutex.withLock { body(&$0) } }
}
