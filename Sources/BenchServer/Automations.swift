import BenchCore
import Foundation

/// How a run's agent stands, as the scheduler sees it.
enum AutomationSight: Equatable, Sendable {
    /// Its tab is there but the agent hasn't taken the prompt yet.
    case starting
    case working
    /// It's asking you something.
    case waiting
    case stopped(said: String?)
    /// Its tab or worktree is gone.
    case gone
}

/// Your automations: prompts lnxbenchd sends to a new agent on a schedule,
/// and what became of each run (D-019). Saved in the state directory.
///
/// After upstream's `Automations` (Bench/Model/Automations.swift): an actor
/// in place of the main-actor model, with what it needs from the rest of
/// lnxbenchd handed in as `Hooks`. The rules are upstream's, unchanged:
/// every half minute each automation is asked whether a time has passed
/// since it was last looked at; one that's due starts an ordinary agent,
/// and the run is followed until that agent stops. A host doesn't sleep,
/// but lnxbenchd can be stopped: a time missed meanwhile runs when it's
/// back, once, however many were missed (unless it's more than 6 hours
/// late, or the automation skips missed times).
actor Automations {
    /// Where a run's agent is.
    struct Started: Sendable {
        var projectID: UUID
        var tabID: UUID?
        var branch: String?
    }

    struct Problem: Error, CustomStringConvertible {
        var message: String
        var description: String { message }
    }

    /// What the scheduler asks of the rest of lnxbenchd.
    struct Hooks: Sendable {
        /// Starts a run's agent.
        var start: @Sendable (Automation, _ due: Date) async throws -> Started
        /// How a run's agent stands now.
        var look: @Sendable (AutomationRun) async -> AutomationSight
        /// How much of the plan a run of this automation would draw on is
        /// used, 0 to 100, or nil when there's no plan to speak of.
        var percentUsed: @Sendable (Automation) async -> Double? = { _ in nil }
        /// Removes a finished run's worktree when it holds nothing. Says
        /// whether it did.
        var tidy: @Sendable (AutomationRun) async -> Bool = { _ in false }
        /// Tells you something went wrong while you weren't looking: a
        /// title and a line under it.
        var announce: @Sendable (String, String) async -> Void = { _, _ in }
    }

    private(set) var all: [Automation] = []
    /// Newest first.
    private(set) var runs: [AutomationRun] = []

    private var hooks: Hooks?

    /// How long a run may sit without its agent taking the prompt before
    /// it's given up on: the agent's program is missing, or never started.
    static let startAllowance: TimeInterval = 300
    static let keptRuns = 300

    private struct Saved: Codable {
        var automations: [Automation]
        var runs: [AutomationRun]
    }

    private let file: URL
    private var isTicking = false

    init(file: URL, hooks: Hooks? = nil) {
        self.file = file
        self.hooks = hooks
        guard let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let saved = try? decoder.decode(Saved.self, from: data) {
            all = saved.automations
            runs = saved.runs
        } else {
            // Kept for a look, not read again.
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
        }
    }

    /// Sets what it asks of the rest of lnxbenchd, once that's there.
    func setHooks(_ hooks: Hooks) { self.hooks = hooks }

    private func write() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(Saved(automations: all, runs: runs)) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    // MARK: The list

    /// What paired devices are shown (`ServerMessage.automations`).
    var list: AutomationList { AutomationList.trimmed(automations: all, runs: runs) }

    func automation(_ id: UUID) -> Automation? { all.first { $0.id == id } }

    /// An automation's runs, newest first.
    func runs(of id: UUID) -> [AutomationRun] { runs.filter { $0.automationID == id } }

    func lastRun(of id: UUID) -> AutomationRun? { runs.first { $0.automationID == id } }

    /// Adds one. Its first run is the first time due from now.
    func add(_ automation: Automation, now: Date = .now) {
        var automation = automation
        automation.lastHandled = now
        all.append(automation)
        write()
    }

    /// Saves changes to one. A changed schedule counts from now, so the
    /// old schedule's missed time doesn't fire under the new one.
    func update(_ automation: Automation, now: Date = .now) {
        guard let index = all.firstIndex(where: { $0.id == automation.id }) else { return }
        var automation = automation
        // So does one that's being turned back on.
        if automation.schedule != all[index].schedule || (all[index].isPaused && !automation.isPaused) { automation.lastHandled = now }
        all[index] = automation
        write()
    }

    /// Adds an automation, or replaces the one with its id, as other
    /// devices do. Returns what's wrong with it, if anything.
    @discardableResult
    func save(_ automation: Automation, now: Date = .now) -> String? {
        var automation = automation
        automation.name = automation.name.trimmingCharacters(in: .whitespacesAndNewlines)
        automation.prompt = automation.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if automation.prompt.isEmpty { return "Say what the automation should do." }
        if automation.name.isEmpty { automation.name = Automation.suggestedName(from: automation.prompt) }
        if all.contains(where: { $0.id != automation.id && $0.name.caseInsensitiveCompare(automation.name) == .orderedSame }) {
            return "There's already an automation called “\(automation.name)”. Give this one another name."
        }
        if !automation.isPaused, automation.isPastLastDay(at: now) {
            return "That end date has already passed. Pick today or later."
        }
        if let existing = self.automation(automation.id) {
            // When it was made, and what it has already run, are this host's to say.
            automation.created = existing.created
            automation.lastHandled = existing.lastHandled
            if automation.isPaused != existing.isPaused || !automation.isPaused { automation.pausedReason = nil }
            update(automation, now: now)
        } else {
            automation.created = now
            automation.pausedReason = nil
            add(automation, now: now)
        }
        return nil
    }

    /// Pauses one, or starts it again (`Automation.setPaused`).
    func setPaused(_ paused: Bool, id: UUID, now: Date = .now) {
        guard let index = all.firstIndex(where: { $0.id == id }), all[index].isPaused != paused else { return }
        all[index].setPaused(paused, now: now)
        write()
    }

    /// Removes one and its history. Agents its runs started stay.
    func remove(_ id: UUID) {
        all.removeAll { $0.id == id }
        runs.removeAll { $0.automationID == id }
        write()
    }

    // MARK: Running

    /// Looks at the clock: settles the runs whose agents have stopped,
    /// then starts whatever is due, then ends what's past its last day.
    func tick(now: Date = .now) async {
        guard !isTicking else { return }
        isTicking = true
        defer { isTicking = false }
        await settle(now: now)
        for automation in all {
            guard let due = automation.due(at: now) else { continue }
            if let index = all.firstIndex(where: { $0.id == automation.id }) { all[index].lastHandled = now }
            write()
            let running = runs.contains { $0.automationID == automation.id && $0.state == .running }
            switch automation.decide(due: due, now: now, isRunning: running, percentUsed: await hooks?.percentUsed(automation)) {
            case .run:
                await begin(automation, due: due, now: now)
            case .skip(let why):
                // Skipped at the time it was looked at, which is when you'd have seen it run.
                record(AutomationRun(automationID: automation.id, due: due, started: now, state: .skipped, note: why, ended: now))
            }
        }
        endFinished(now: now)
    }

    /// Switches off the ones whose last day is over. They stay in the
    /// list, to start again with a new one.
    private func endFinished(now: Date) {
        let over = all.indices.filter { !all[$0].isPaused && all[$0].isPastLastDay(at: now) }
        guard !over.isEmpty else { return }
        for index in over { all[index].setPaused(true, now: now) }
        write()
    }

    /// Runs one now, whatever its schedule says, and leaves the schedule
    /// as it was.
    @discardableResult
    func runNow(_ id: UUID, now: Date = .now) async -> AutomationRun? {
        guard let automation = automation(id) else { return nil }
        return await begin(automation, due: now, now: now)
    }

    @discardableResult
    private func begin(_ automation: Automation, due: Date, now: Date) async -> AutomationRun {
        // The run before this one, if it left nothing behind, makes way.
        if let last = runs.first(where: { $0.automationID == automation.id && $0.state != .skipped }),
            last.state == .finished, last.branch != nil, last.projectID != nil, await hooks?.tidy(last) == true
        {
            var cleared = last
            cleared.projectID = nil
            cleared.tabID = nil
            record(cleared)
        }
        var run = AutomationRun(automationID: automation.id, due: due, started: now)
        record(run)
        do {
            guard let hooks else { throw Problem(message: "lnxbenchd isn't ready to start agents yet.") }
            let started = try await hooks.start(automation, due)
            run.projectID = started.projectID
            run.tabID = started.tabID
            run.branch = started.branch
        } catch {
            run.state = .failed
            run.note = Self.describe(error)
            run.ended = now
        }
        record(run)
        if run.state == .failed { await pauseIfItKeepsFailing(automation.id) }
        return run
    }

    /// Pauses an automation whose last few runs all failed to start, so
    /// it doesn't go on failing every time unseen.
    private func pauseIfItKeepsFailing(_ id: UUID) async {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        let name = all[index].name
        let why = lastRun(of: id)?.note ?? ""
        let recent = runs(of: id).filter { $0.state != .skipped }.prefix(Automation.failuresBeforePausing)
        guard recent.count == Automation.failuresBeforePausing, recent.allSatisfy({ $0.state == .failed }),
            !all[index].isPaused
        else {
            await hooks?.announce("“\(name)” didn't start", why)
            return
        }
        all[index].isPaused = true
        all[index].pausedReason = "Paused after failing \(Automation.failuresBeforePausing) times in a row."
        write()
        await hooks?.announce("“\(name)” is paused", "It failed \(Automation.failuresBeforePausing) times in a row. \(why)")
    }

    /// Adds a run, or replaces the one with its id.
    private func record(_ run: AutomationRun) {
        if let index = runs.firstIndex(where: { $0.id == run.id }) {
            runs[index] = run
        } else {
            runs.insert(run, at: 0)
            if runs.count > Self.keptRuns { runs.removeLast(runs.count - Self.keptRuns) }
        }
        write()
    }

    /// Marks the runs whose agents have stopped as finished, with what
    /// each agent last said.
    private func settle(now: Date) async {
        guard let hooks else { return }
        for run in runs where run.state == .running {
            var changed = run
            switch await hooks.look(run) {
            case .starting:
                guard now.timeIntervalSince(run.started) > Self.startAllowance else { continue }
                changed.state = .failed
                changed.note = "The agent never started. Open its tab to see why."
                changed.ended = now
            case .working:
                changed.needsYou = false
            case .waiting:
                changed.needsYou = true
            case .stopped(let said):
                changed.state = .finished
                changed.needsYou = false
                changed.note = said.map(Self.shortened)
                changed.ended = now
            case .gone:
                changed.state = .finished
                changed.needsYou = false
                changed.note = "Its tab was closed before it finished."
                changed.ended = now
            }
            if changed != run { record(changed) }
            if changed.state == .failed { await pauseIfItKeepsFailing(run.automationID) }
        }
    }

    /// Why a run couldn't start, in words.
    static func describe(_ error: any Error) -> String {
        switch error {
        case let problem as Problem: problem.message
        case let failure as Worktrees.Failure: failure.message
        default: "\(error)"
        }
    }

    /// The first few lines of what an agent said, for a row in a list.
    static func shortened(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 400 ? String(trimmed.prefix(400)) + "…" : trimmed
    }

    /// Looks at the clock every half minute until cancelled. The first look
    /// waits a few seconds, so tabs from before a restart are back before
    /// anything is judged.
    func follow(every interval: Duration = .seconds(30), firstAfter: Duration = .seconds(8)) async {
        try? await Task.sleep(for: firstAfter)
        while !Task.isCancelled {
            await tick()
            try? await Task.sleep(for: interval)
        }
    }
}
