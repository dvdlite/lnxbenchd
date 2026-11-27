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

    public init(
        _ projects: [Config.ProjectConfig], sessions: Sessions? = nil, worktrees: WorktreeStore = WorktreeStore(stateDirectory: nil),
        repos: Repos? = nil
    ) {
        list = Shared(projects)
        self.sessions = sessions
        self.worktrees = worktrees
        self.repos = repos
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
        return worktree(id).map { Config.ProjectConfig(path: $0.path, name: $0.branch) }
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

    /// The sidebar right now: each project with its branch and agent tabs.
    public func snapshot() async -> ProjectsSnapshot {
        await sessions?.refresh()
        var list: [CompanionProject] = []
        let worktrees = worktrees.all
        for project in projects {
            let folder = URL(fileURLWithPath: project.path).lastPathComponent
            let git = await Git.info(at: project.path)
            let repoName = git?.topLevel.map { URL(fileURLWithPath: $0).lastPathComponent } ?? folder
            let tabs = await sessions?.companionSessions(projectPath: project.path) ?? []
            let lines = git == nil ? nil : await uncommitted(project.path, tabs)
            list.append(
                CompanionProject(
                    id: Self.id(for: project.path),
                    name: project.name ?? folder,
                    repoName: repoName,
                    path: project.path,
                    branch: git?.branch,
                    activity: Self.activity(of: tabs),
                    sessions: tabs,
                    isGit: git != nil,
                    uncommittedAdditions: lines?.additions,
                    uncommittedDeletions: lines?.deletions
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
                        isGit: true,
                        uncommittedAdditions: lines?.additions,
                        uncommittedDeletions: lines?.deletions
                    ))
            }
        }
        return ProjectsSnapshot(projects: list)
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
