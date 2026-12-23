import BenchCore
import Foundation
import Synchronization
import Testing
@testable import BenchServer

// From upstream's BenchTests/AutomationsTests.swift (`AutomationsTests`).
// lnxbenchd: `Automations` is an actor with its hooks handed in, so the
// tests set them through `Harness` and await what they read; the sheet's
// tests (`AutomationDraftTests`) are the Mac's views and aren't copied.

/// Automations: starting what's due, following each run until its agent
/// stops, and keeping all of it across a relaunch.
struct AutomationsTests {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("automations-\(UUID().uuidString).json")
    private let project = UUID()
    private let created = Date(timeIntervalSince1970: 1_800_000_000)

    private func hourly(_ name: String = "Sweep") -> Automation {
        Automation(name: name, prompt: "Sweep up", projectID: project, schedule: AutomationSchedule(every: .hour))
    }

    /// Runs "start" by being written down, and agents stand however
    /// `sight` says.
    final class Harness: Sendable {
        let started = Mutex<[String]>([])
        let sight = Mutex<AutomationSight>(.working)
        let used = Mutex<Double?>(nil)
        let told = Mutex<[String]>([])
        let tidied = Mutex<[UUID]>([])
        let leftNothing = Mutex(false)
        /// Set, and starting fails with it.
        let failure = Mutex<String?>(nil)

        var hooks: Automations.Hooks {
            Automations.Hooks(
                start: { automation, _ in
                    if let failure = self.failure.withLock({ $0 }) { throw Automations.Problem(message: failure) }
                    self.started.withLock { $0.append(automation.name) }
                    return Automations.Started(projectID: UUID(), tabID: UUID(), branch: "auto/\(automation.name.lowercased())")
                },
                look: { _ in self.sight.withLock { $0 } },
                percentUsed: { _ in self.used.withLock { $0 } },
                tidy: { run in
                    self.tidied.withLock { $0.append(run.id) }
                    return self.leftNothing.withLock { $0 }
                },
                announce: { title, _ in self.told.withLock { $0.append(title) } })
        }
        var names: [String] { started.withLock { $0 } }
        func set(_ sight: AutomationSight) { self.sight.withLock { $0 = sight } }
    }

    private func automations() -> (Automations, Harness) {
        let harness = Harness()
        return (Automations(file: file, hooks: harness.hooks), harness)
    }

    @Test func startsWhatIsDueAndOnlyOnce() async {
        let (automations, h) = automations()
        await automations.add(hourly(), now: created)
        await automations.tick(now: created.addingTimeInterval(60))
        #expect(h.names.isEmpty)
        // Five hours on, as after lnxbenchd was stopped a while: one run, not five.
        let later = created.addingTimeInterval(5 * 3600)
        await automations.tick(now: later)
        await automations.tick(now: later.addingTimeInterval(30))
        #expect(h.names == ["Sweep"])
        let run = await automations.runs.first
        #expect(run?.state == .running)
        #expect(run?.branch == "auto/sweep")
        #expect(run?.lateBy != nil)
    }

    @Test func aPausedOneWaitsAndComingBackStartsFresh() async {
        let (automations, h) = automations()
        let sweep = hourly()
        await automations.add(sweep, now: created)
        await automations.setPaused(true, id: sweep.id)
        await automations.tick(now: created.addingTimeInterval(3 * 3600))
        #expect(h.names.isEmpty)
        // What was due while it was paused stays missed.
        let back = created.addingTimeInterval(3 * 3600 + 60)
        await automations.setPaused(false, id: sweep.id, now: back)
        await automations.tick(now: back.addingTimeInterval(30))
        #expect(h.names.isEmpty)
        await automations.tick(now: back.addingTimeInterval(3600))
        #expect(h.names == ["Sweep"])
    }

    @Test func followsARunUntilItsAgentStops() async {
        let (automations, h) = automations()
        let sweep = hourly()
        await automations.add(sweep, now: created)
        let now = created.addingTimeInterval(3600)
        await automations.tick(now: now)
        h.set(.waiting)
        await automations.tick(now: now.addingTimeInterval(30))
        #expect(await automations.lastRun(of: sweep.id)?.needsYou == true)
        #expect(await automations.lastRun(of: sweep.id)?.state == .running)
        h.set(.stopped(said: "Swept 3 files."))
        await automations.tick(now: now.addingTimeInterval(60))
        let run = await automations.lastRun(of: sweep.id)
        #expect(run?.state == .finished)
        #expect(run?.needsYou == false)
        #expect(run?.note == "Swept 3 files.")
        #expect(run?.ended == now.addingTimeInterval(60))
    }

    @Test func anAgentThatNeverStartsFailsTheRunAfterAWhile() async {
        let (automations, h) = automations()
        let sweep = hourly()
        await automations.add(sweep, now: created)
        h.set(.starting)
        let now = created.addingTimeInterval(3600)
        await automations.tick(now: now)
        await automations.tick(now: now.addingTimeInterval(60))
        #expect(await automations.lastRun(of: sweep.id)?.state == .running)
        await automations.tick(now: now.addingTimeInterval(Automations.startAllowance + 30))
        #expect(await automations.lastRun(of: sweep.id)?.state == .failed)
    }

    @Test func aRunThatCantStartSaysWhy() async {
        let (automations, h) = automations()
        h.failure.withLock { $0 = "Its project is no longer on buildbox." }
        let sweep = hourly()
        await automations.add(sweep, now: created)
        let run = await automations.runNow(sweep.id, now: created)
        #expect(run?.state == .failed)
        #expect(run?.note == "Its project is no longer on buildbox.")
    }

    @Test func runningOneNowLeavesItsScheduleAlone() async {
        let (automations, h) = automations()
        let sweep = hourly()
        await automations.add(sweep, now: created)
        let next = await automations.automation(sweep.id)?.nextRun()
        await automations.runNow(sweep.id, now: created.addingTimeInterval(120))
        #expect(h.names == ["Sweep"])
        #expect(await automations.automation(sweep.id)?.nextRun() == next)
    }

    @Test func aNewScheduleCountsFromNow() async {
        let (automations, h) = automations()
        var sweep = hourly()
        await automations.add(sweep, now: created)
        // Hours pass unseen, then the schedule changes: the old one's
        // missed time doesn't fire under the new one.
        let later = created.addingTimeInterval(4 * 3600)
        sweep.schedule = AutomationSchedule(every: .hour, minute: 30)
        await automations.update(sweep, now: later)
        await automations.tick(now: later.addingTimeInterval(10))
        #expect(h.names.isEmpty)
    }

    @Test func keepsEverythingAcrossARelaunch() async {
        let (automations, _) = automations()
        let sweep = hourly()
        await automations.add(sweep, now: created)
        await automations.tick(now: created.addingTimeInterval(3600))
        let again = Automations(file: file)
        #expect(await again.all.map(\.name) == ["Sweep"])
        #expect(await again.runs.count == 1)
        #expect(await again.runs.first?.automationID == sweep.id)
        await again.remove(sweep.id)
        #expect(await Automations(file: file).all.isEmpty)
        #expect(await Automations(file: file).runs.isEmpty)
        try? FileManager.default.removeItem(at: file)
    }

    // MARK: The safety rules

    @Test func skipsARunWhileTheLastIsStillGoing() async {
        let (automations, h) = automations()
        let sweep = hourly()
        await automations.add(sweep, now: created)
        await automations.tick(now: created.addingTimeInterval(3600))
        // Still working an hour on.
        await automations.tick(now: created.addingTimeInterval(2 * 3600))
        #expect(h.names == ["Sweep"])
        #expect(await automations.runs.first?.state == .skipped)
        #expect(await automations.runs.first?.note == "Its last run was still going.")
        // Once it stops, the next one starts.
        h.set(.stopped(said: "Done."))
        await automations.tick(now: created.addingTimeInterval(3 * 3600))
        #expect(h.names == ["Sweep", "Sweep"])
    }

    @Test func skipsARunWhenThePlanIsNearlySpent() async {
        let (automations, h) = automations()
        h.used.withLock { $0 = 85 }
        await automations.add(hourly(), now: created)
        await automations.tick(now: created.addingTimeInterval(3600))
        #expect(h.names.isEmpty)
        #expect(await automations.runs.first?.state == .skipped)
        h.used.withLock { $0 = 20 }
        await automations.tick(now: created.addingTimeInterval(2 * 3600))
        #expect(h.names == ["Sweep"])
    }

    @Test func runNowIgnoresTheRules() async {
        let (automations, h) = automations()
        h.used.withLock { $0 = 99 }
        let sweep = hourly()
        await automations.add(sweep, now: created)
        await automations.runNow(sweep.id, now: created.addingTimeInterval(60))
        #expect(h.names == ["Sweep"])
    }

    @Test func pausesItselfAfterThreeFailuresAndSaysWhy() async {
        let (automations, h) = automations()
        h.failure.withLock { $0 = "No such project." }
        let sweep = hourly()
        await automations.add(sweep, now: created)
        for hour in 1...2 { await automations.tick(now: created.addingTimeInterval(Double(hour) * 3600)) }
        #expect(await automations.automation(sweep.id)?.isPaused == false)
        await automations.tick(now: created.addingTimeInterval(3 * 3600))
        #expect(await automations.automation(sweep.id)?.isPaused == true)
        #expect(await automations.automation(sweep.id)?.pausedReason == "Paused after failing 3 times in a row.")
        #expect(h.told.withLock { $0 } == ["“Sweep” didn't start", "“Sweep” didn't start", "“Sweep” is paused"])
        // Turning it back on clears the reason.
        await automations.setPaused(false, id: sweep.id, now: created.addingTimeInterval(4 * 3600))
        #expect(await automations.automation(sweep.id)?.pausedReason == nil)
    }

    @Test func clearsAwayTheLastRunWhenItLeftNothingBehind() async {
        let (automations, h) = automations()
        let sweep = hourly()
        await automations.add(sweep, now: created)
        await automations.tick(now: created.addingTimeInterval(3600))
        h.set(.stopped(said: "Nothing to do."))
        await automations.tick(now: created.addingTimeInterval(3660))
        let first = await automations.runs[0]
        #expect(h.tidied.withLock { $0 }.isEmpty)
        // The next run asks, and the first keeps its place when it has work in it.
        await automations.tick(now: created.addingTimeInterval(2 * 3600))
        #expect(h.tidied.withLock { $0 } == [first.id])
        #expect(await automations.runs.first { $0.id == first.id }?.projectID != nil)
        h.set(.stopped(said: "Nothing to do."))
        await automations.tick(now: created.addingTimeInterval(2 * 3600 + 60))
        let second = await automations.runs[0]
        h.leftNothing.withLock { $0 = true }
        await automations.tick(now: created.addingTimeInterval(3 * 3600))
        #expect(h.tidied.withLock { $0 }.last == second.id)
        let cleared = await automations.runs.first { $0.id == second.id }
        #expect(cleared?.projectID == nil)
        #expect(cleared?.note == "Nothing to do.")
    }

    // MARK: The last day

    @Test func switchesItselfOffOnceItsLastDayIsOver() async {
        let (automations, h) = automations()
        var sweep = hourly()
        sweep.lastDay = CalendarDay(created)
        await automations.add(sweep, now: created)
        let midnight = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: created))!
        await automations.tick(now: midnight.addingTimeInterval(-60))
        #expect(await automations.automation(sweep.id)?.isPaused == false)
        let runs = h.names.count
        await automations.tick(now: midnight.addingTimeInterval(2 * 3600))
        #expect(h.names.count == runs)
        // Off, with its last day and history kept, and still off later.
        let ended = await automations.automation(sweep.id)
        #expect(ended?.hasEnded(at: midnight) == true)
        #expect(ended?.lastDay == sweep.lastDay)
        #expect(ended?.pausedReason == nil)
        #expect(await Automations(file: file).automation(sweep.id)?.isPaused == true)
        await automations.tick(now: midnight.addingTimeInterval(9 * 3600))
        #expect(h.names.count == runs)
    }

    @Test func anEndedOneStartsAgainWithANewLastDay() async {
        let (automations, h) = automations()
        var sweep = hourly()
        sweep.lastDay = CalendarDay(created)
        await automations.add(sweep, now: created)
        let later = created.addingTimeInterval(10 * 86400)
        await automations.tick(now: later)
        var again = await automations.automation(sweep.id)!
        #expect(again.isPaused)
        // Its prompt can change while it's off, but it can't come back on a day that's gone.
        again.prompt = "Sweep twice"
        #expect(await automations.save(again, now: later) == nil)
        again.isPaused = false
        #expect(await automations.save(again, now: later)?.contains("already passed") == true)
        again.lastDay = CalendarDay(later.addingTimeInterval(7 * 86400))
        #expect(await automations.save(again, now: later) == nil)
        // What was due while it was off stays missed.
        let before = h.names.count
        await automations.tick(now: later.addingTimeInterval(1))
        #expect(h.names.count == before)
        await automations.tick(now: later.addingTimeInterval(3600))
        #expect(h.names.count == before + 1)
    }

    // MARK: Saving, from another device

    @Test func savingChecksTheNameAndKeepsWhatThisHostKnows() async {
        let (automations, _) = automations()
        let sweep = hourly()
        #expect(await automations.save(sweep, now: created) == nil)
        #expect(await automations.save(hourly("sweep"), now: created)?.contains("already an automation") == true)
        var blank = hourly("Other")
        blank.prompt = "  "
        #expect(await automations.save(blank, now: created) != nil)
        #expect(await automations.all.count == 1)
        // Another device sends it back with its own idea of the dates.
        await automations.tick(now: created.addingTimeInterval(3600))
        var edited = sweep
        edited.prompt = "Sweep twice"
        edited.lastHandled = .distantPast
        edited.created = .distantPast
        #expect(await automations.save(edited, now: created.addingTimeInterval(3700)) == nil)
        let saved = await automations.automation(sweep.id)
        #expect(saved?.prompt == "Sweep twice")
        #expect(saved?.created == created)
        #expect(saved?.lastHandled == created.addingTimeInterval(3600))
    }

    @Test func aBlankNameIsTakenFromThePromptOnSaving() async {
        let (automations, _) = automations()
        var unnamed = hourly("")
        unnamed.prompt = "Summarize the open pull requests and what needs me."
        #expect(await automations.save(unnamed, now: created) == nil)
        #expect(await automations.all.first?.name == "Summarize the open pull requests")
    }
}
