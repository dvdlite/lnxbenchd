import BenchCore
import Foundation

/// Starts an automation's run as an ordinary agent, and reads how it's
/// getting on. After upstream's `AutomationRunner` and the hooks
/// `BenchApp` gives `Automations`, on lnxbenchd's projects and tabs.
extension Server {
    /// Sets the scheduler going: its hooks, then a look every half minute.
    public func followAutomations() async {
        await automations.setHooks(automationHooks)
        await automations.follow()
    }

    var automationHooks: Automations.Hooks {
        Automations.Hooks(
            start: { automation, due in try await self.startRun(of: automation, due: due) },
            look: { run in await self.sight(of: run) },
            percentUsed: { automation in await self.percentUsed(by: automation) },
            tidy: { run in await self.tidy(run) },
            announce: { title, message in
                logger.info("automation: \(title) \(message)")
                await self.notifier.notify(title: title, body: message, kind: .messages, project: nil, session: nil)
            })
    }

    func startRun(of automation: Automation, due: Date) async throws -> Automations.Started {
        guard let project = projects.project(automation.projectID) else {
            throw Automations.Problem(message: "Its project is no longer on \(config.name).")
        }
        if let wanted = automation.agent, wanted != .claude {
            throw Automations.Problem(message: "Its agent, \(wanted.rawValue), isn't set up on \(config.name). Only Claude runs here.")
        }
        let prompt = automation.runPrompt
        switch automation.place {
        case .branch:
            guard let parent = projects.root(of: automation.projectID) else {
                throw Automations.Problem(message: "Its project is no longer on \(config.name).")
            }
            guard await Git.info(at: parent.path) != nil else {
                throw Automations.Problem(
                    message:
                        "\(parent.name ?? URL(fileURLWithPath: parent.path).lastPathComponent) isn't a git repository, so there's no branch to make. Have it run in the project folder instead."
                )
            }
            let branch = Self.unused(automation.branch(for: due), among: await TaskSplitter.existingBranches(parent.path))
            let started = try await startAgent(
                parentID: automation.projectID, prompt: prompt, branch: branch, base: nil, model: automation.model,
                effort: automation.effort)
            logger.info("automation started an agent", metadata: ["automation": .string(automation.name), "branch": .string(branch)])
            return Automations.Started(projectID: started.project, tabID: started.tab, branch: branch)
        case .folder:
            let tab = try await sessions.start(
                projectPath: project.path, prompt: prompt, model: automation.model, effort: automation.effort)
            logger.info("automation opened a tab", metadata: ["automation": .string(automation.name), "project": .string(project.path)])
            return Automations.Started(projectID: automation.projectID, tabID: tab, branch: nil)
        }
    }

    /// `branch`, or with `-2`, `-3` and so on when that's taken. After
    /// upstream's `Worktrees.unusedBranch`.
    static func unused(_ branch: String, among existing: Set<String>) -> String {
        guard existing.contains(branch) else { return branch }
        var number = 2
        while existing.contains("\(branch)-\(number)") { number += 1 }
        return "\(branch)-\(number)"
    }

    func sight(of run: AutomationRun) async -> AutomationSight {
        guard let projectID = run.projectID, projects.project(projectID) != nil, let tabID = run.tabID, await sessions.has(tabID) else {
            return .gone
        }
        await sessions.refresh()
        guard let live = await sessions.companionSession(id: tabID) else { return .starting }
        switch live.activity {
        case .working, .remoteWorking:
            return .working
        case .waiting, .attention:
            // Asking before it starts, like whether to trust a new folder, counts too.
            return .waiting
        case .idle, .done:
            // Idle with no stop since the run began is a tab still coming up.
            guard let stopped = live.stoppedAt, stopped >= run.started else { return .starting }
            let said = await sessions.transcriptPath(tabID).flatMap(StateReader.lastAssistantMessage(transcript:))
                .map { MarkdownPlain.line($0, limit: 220) }
            return .stopped(said: said ?? live.summary)
        }
    }

    /// The most of Claude's plan that's used, 0 to 100: its 5-hour and
    /// weekly limits, not per-model or spending ones. Nil when nothing's
    /// known, or for another agent.
    func percentUsed(by automation: Automation) async -> Double? {
        guard (automation.agent ?? .claude) == .claude else { return nil }
        let now = Date()
        return await sessions.planUsage()?.limits
            .filter { !$0.isPerModel && $0.dollars == nil && $0.resetsAt.map { $0 > now } != false }
            .map(\.percent).max()
    }

    /// Removes a finished run's worktree when nothing would be lost: its
    /// agent has stopped, and it has no changes and no commits of its
    /// own. A pushed branch with commits stays: it may have a pull request
    /// open.
    func tidy(_ run: AutomationRun) async -> Bool {
        guard let projectID = run.projectID, let worktree = projects.worktree(projectID) else { return false }
        await sessions.refresh()
        for tab in await sessions.tabs(inProject: worktree.path) {
            if let live = await sessions.companionSession(id: tab), [.working, .remoteWorking, .waiting].contains(live.activity) {
                return false
            }
        }
        let git = GitClient(root: URL(fileURLWithPath: worktree.path))
        guard let status = try? await git.string(["status", "--porcelain"]), status.isEmpty,
            let own = await git.optionalString([
                "rev-list", "--count", "HEAD", "--not", "--exclude=refs/heads/\(worktree.branch)", "--branches",
                "--exclude=refs/remotes/*/\(worktree.branch)", "--remotes",
            ]), Int(own) == 0
        else { return false }
        do {
            try await removeAgent(projectID: projectID)
            return true
        } catch {
            return false
        }
    }
}
