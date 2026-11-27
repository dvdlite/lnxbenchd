import BenchCore
import Foundation
import Logging
import Testing
@testable import BenchServer

/// Agents on a branch: real git worktrees, the fake Claude in a test tmux server.
@Suite(.serialized) struct WorktreeTests {
    struct Fixture {
        let server: Server
        let root: URL
        let repo: String
        let plain: String

        func git(_ arguments: String...) async -> String? {
            await Git.run(["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments)
        }

        func finish() async {
            await server.sessions.tmux.killServer()
            let folder = (ProcessInfo.processInfo.environment["TMUX_TMPDIR"] ?? "/tmp") + "/tmux-\(getuid())"
            try? FileManager.default.removeItem(atPath: folder + "/" + server.sessions.tmux.socket)
            try? FileManager.default.removeItem(at: root)
        }
    }

    func withFixture(_ body: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-wt-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("app"), plain = root.appendingPathComponent("plain")
        for folder in [repo, plain] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let config = Config(
            name: "test", stateDirectory: root.appendingPathComponent("state"),
            projects: [.init(path: repo.path, name: "App"), .init(path: plain.path, name: nil)],
            claudeCommand: "python3 \(shellQuote(SessionTests.fake))",
            tmuxSocket: "lnxbenchd-test-\(UUID().uuidString.prefix(8))",
            claudeConfigDirectory: root.appendingPathComponent("claude"))
        var logger = Logger(label: "test")
        logger.logLevel = .critical
        let f = Fixture(server: Server(config: config, logger: logger), root: root, repo: repo.path, plain: plain.path)
        _ = await f.git("init", "-q", "-b", "main")
        try Data("hello\n".utf8).write(to: repo.appendingPathComponent("README"))
        try Data("SECRET=1\n".utf8).write(to: repo.appendingPathComponent(".env"))
        try Data("x\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
        _ = await f.git("add", "README", ".gitignore")
        _ = await f.git("commit", "-q", "-m", "first")
        do {
            try await body(f)
        } catch {
            await f.finish()
            throw error
        }
        await f.finish()
    }

    func waitUntil(_ what: String, _ check: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("timed out waiting for \(what)")
        throw CancellationError()
    }

    @Test func anAgentGetsItsOwnBranchAndFolder() async throws {
        try await withFixture { f in
            let parentID = Projects.id(for: f.repo)
            let started = try await f.server.startAgent(parentID: parentID, prompt: "Add a dark mode toggle", branch: "", base: nil)
            let worktree = try #require(f.server.projects.worktree(started.project))
            #expect(
                worktree.path == f.root.appendingPathComponent("app.worktrees").path + "/"
                    + worktree.branch.replacingOccurrences(of: "/", with: "-"))
            #expect(worktree.branch == BranchNames.suggest(from: "Add a dark mode toggle"))
            #expect(worktree.base == "main")
            #expect(await Git.info(at: worktree.path)?.branch == worktree.branch)
            // The .env came along; it isn't in git.
            #expect(FileManager.default.fileExists(atPath: worktree.path + "/.env"))
            #expect(FileManager.default.fileExists(atPath: worktree.path + "/README"))

            // In the sidebar under its parent, with its tab working on the prompt.
            try await waitUntil("the agent's first turn") {
                let snapshot = await f.server.projects.snapshot()
                return snapshot.projects.first { $0.id == started.project }?.sessions.first?.summary == "You said: Add a dark mode toggle"
            }
            let snapshot = await f.server.projects.snapshot()
            #expect(snapshot.projects.map(\.name) == ["App", worktree.branch, "plain"])
            let row = try #require(snapshot.projects.first { $0.id == started.project })
            #expect(row.parentID == parentID)
            #expect(row.branch == worktree.branch)
            #expect(row.sessions.map(\.id) == [started.tab])
            // Its own tabs and history work like any project's.
            #expect(f.server.projects.project(started.project)?.path == worktree.path)
        }
    }

    @Test func branchesAndPlacesAreChecked() async throws {
        try await withFixture { f in
            let parentID = Projects.id(for: f.repo)
            let first = try await f.server.startAgent(parentID: parentID, prompt: "one", branch: "feat/one", base: "main")
            await #expect(throws: Worktrees.Failure.self) {
                try await f.server.startAgent(parentID: parentID, prompt: "again", branch: "feat/one", base: nil)
            }
            await #expect(throws: Worktrees.Failure(message: "“bad..name” isn't a valid branch name.")) {
                try await f.server.startAgent(parentID: parentID, prompt: "x", branch: "bad..name", base: nil)
            }
            await #expect(throws: Worktrees.Failure.self) {
                try await f.server.startAgent(parentID: parentID, prompt: "x", branch: "-delete", base: nil)
            }
            await #expect(throws: Worktrees.Failure.self) {
                try await f.server.startAgent(parentID: parentID, prompt: "x", branch: "feat/two", base: "--orphan")
            }
            await #expect(throws: Worktrees.Failure(message: "plain isn't a git repository.")) {
                try await f.server.startAgent(parentID: Projects.id(for: f.plain), prompt: "x", branch: "b", base: nil)
            }
            await #expect(throws: Worktrees.Failure.self) {
                try await f.server.startAgent(parentID: UUID(), prompt: "x", branch: "b", base: nil)
            }
            // From a worktree's own menu: a sibling under the same parent.
            let second = try await f.server.startAgent(parentID: first.project, prompt: "two", branch: "feat/two", base: nil)
            #expect(f.server.projects.worktree(second.project)?.parentPath == f.repo)
            #expect(f.server.projects.worktrees.all.count == 2)
        }
    }

    @Test func discardingRemovesTabsFolderAndBranch() async throws {
        try await withFixture { f in
            let parentID = Projects.id(for: f.repo)
            let started = try await f.server.startAgent(parentID: parentID, prompt: "temporary", branch: "feat/temp", base: nil)
            let worktree = try #require(f.server.projects.worktree(started.project))
            // The configured project itself is never removed.
            await #expect(throws: Worktrees.Failure.self) { try await f.server.removeAgent(projectID: parentID) }
            #expect(FileManager.default.fileExists(atPath: f.repo + "/README"))

            try await f.server.removeAgent(projectID: started.project)
            #expect(f.server.projects.worktree(started.project) == nil)
            #expect(!FileManager.default.fileExists(atPath: worktree.path))
            #expect(await f.server.sessions.tabs(inProject: worktree.path).isEmpty)
            #expect(await f.git("rev-parse", "--verify", "-q", "refs/heads/feat/temp") == nil)
            #expect(await Worktrees.checkedOutBranches(repo: f.repo).keys.sorted() == ["main"])
            // The shared folder goes once it's empty (deleted in the background).
            try await waitUntil("the worktrees folder to go") {
                !FileManager.default.fileExists(atPath: f.root.appendingPathComponent("app.worktrees").path)
            }
            let snapshot = await f.server.projects.snapshot()
            #expect(snapshot.projects.map(\.name) == ["App", "plain"])
        }
    }

    @Test func worktreesAreKeptAcrossRestartsAndHiddenWithTheirProject() async throws {
        try await withFixture { f in
            let started = try await f.server.startAgent(parentID: Projects.id(for: f.repo), prompt: "keep", branch: "feat/keep", base: nil)
            let again = WorktreeStore(stateDirectory: f.root.appendingPathComponent("state"))
            #expect(again.all.map(\.branch) == ["feat/keep"])
            // The parent taken out of the config: its agents go from the sidebar too.
            f.server.projects.replace(with: [.init(path: f.plain, name: nil)])
            #expect(f.server.projects.worktree(started.project) == nil)
            #expect(await f.server.projects.snapshot().projects.map(\.name) == ["plain"])
        }
    }
}
