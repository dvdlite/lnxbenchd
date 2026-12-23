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

/// Automations end to end (D-019): a run starts a real agent on its own
/// branch, or in a tab in the project folder, is followed until the fake
/// Claude stops, and a run that left nothing is cleared away by the next.
extension WorktreeTests {
    func launches(_ f: Fixture) -> [[String: String]] {
        let text = (try? String(contentsOf: f.root.appendingPathComponent("fake-launches.jsonl"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] }
    }

    func waitForTheRun(_ f: Fixture, _ id: UUID) async throws -> AutomationRun {
        try await waitUntil("the run to finish") {
            await f.server.automations.tick()
            return await f.server.automations.lastRun(of: id)?.state == .finished
        }
        return try #require(await f.server.automations.lastRun(of: id))
    }

    @Test func anAutomationRunsOnItsOwnBranchAndTheNextClearsItAway() async throws {
        try await withFixture { f in
            // The copied .env would otherwise count as a change left behind.
            try Data(".env\n".utf8).write(to: URL(fileURLWithPath: f.repo + "/.git/info/exclude"))
            let automations = f.server.automations
            await automations.setHooks(f.server.automationHooks)
            let sweep = Automation(
                name: "Morning sweep", prompt: "Sweep up", projectID: Projects.id(for: f.repo), model: "opus", effort: .high,
                schedule: AutomationSchedule(every: .day, hour: 7))
            #expect(await automations.save(sweep) == nil)

            let run = try #require(await automations.runNow(sweep.id))
            #expect(run.state == .running)
            let branch = try #require(run.branch)
            #expect(branch == sweep.branch(for: run.due))
            let worktree = try #require(run.projectID.flatMap { f.server.projects.worktree($0) })
            #expect(worktree.branch == branch)
            let finished = try await waitForTheRun(f, sweep.id)
            #expect(finished.note?.hasPrefix("You said: Sweep up") == true)
            #expect(finished.needsYou == false)
            // On the model and effort it names.
            #expect(launches(f).contains { $0["cwd"] == worktree.path && $0["model"] == "opus" && $0["effort"] == "high" })

            // Nothing changed and nothing committed: the next run takes its place.
            // Its branch went with it, so the new run can have the name again.
            let next = try #require(await automations.runNow(sweep.id))
            #expect(next.state == .running)
            #expect(await automations.runs.first { $0.id == run.id }?.projectID == nil)
            #expect(next.branch == branch && next.projectID == run.projectID)
            _ = try await waitForTheRun(f, sweep.id)

            // A run that left a change behind stays for you to look at.
            try Data("left\n".utf8).write(to: URL(fileURLWithPath: worktree.path + "/notes.txt"))
            let third = try #require(await automations.runNow(sweep.id))
            #expect(await automations.runs.first { $0.id == next.id }?.projectID != nil)
            #expect(FileManager.default.fileExists(atPath: worktree.path + "/notes.txt"))
            #expect(third.branch != branch)
        }
    }

    @Test func anAutomationCanRunInTheProjectFolder() async throws {
        try await withFixture { f in
            let automations = f.server.automations
            await automations.setHooks(f.server.automationHooks)
            let report = Automation(
                name: "Report", prompt: "Say what's open", projectID: Projects.id(for: f.plain),
                schedule: AutomationSchedule(every: .weekday, hour: 9), place: .folder)
            #expect(await automations.save(report) == nil)
            let run = try #require(await automations.runNow(report.id))
            #expect(run.state == .running && run.branch == nil)
            #expect(run.projectID == Projects.id(for: f.plain))
            let finished = try await waitForTheRun(f, report.id)
            #expect(finished.note?.hasPrefix("You said: Say what's open") == true)
            // Nothing asked for, nothing passed: Claude's own model and effort.
            #expect(!launches(f).contains { $0["cwd"] == f.plain })

            // A branch needs a repository, and only Claude runs here.
            var branched = report
            branched.id = UUID()
            branched.name = "Branched"
            branched.place = .branch
            #expect(await automations.save(branched) == nil)
            let refused = await automations.runNow(branched.id)
            #expect(refused?.state == .failed)
            #expect(refused?.note?.contains("isn't a git repository") == true)
            var codex = report
            codex.id = UUID()
            codex.name = "Codex"
            codex.agent = .codex
            #expect(await automations.save(codex) == nil)
            #expect(await automations.runNow(codex.id)?.note?.contains("Only Claude runs here") == true)
        }
    }
}
