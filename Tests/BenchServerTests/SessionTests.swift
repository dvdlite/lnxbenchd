import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// Tabs end to end: a real tmux server of the test's own, the fake Claude
/// (`fake-claude.py`) running upstream's hooks, and lnxbenchd reading it all
/// back the way the app will see it.
@Suite(.serialized) struct SessionTests {
    static let fake = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("fake-claude.py").path

    struct Fixture {
        let sessions: Sessions
        let project: URL
        let root: URL

        /// Polls until `check` holds for the tab, or fails after a while.
        func waitFor(
            _ id: UUID, _ what: String, timeout: TimeInterval = 10,
            _ check: (CompanionSession) -> Bool
        ) async throws -> CompanionSession {
            let deadline = Date.now.addingTimeInterval(timeout)
            var last: CompanionSession?
            while Date.now < deadline {
                await sessions.refresh(force: true)
                last = await sessions.companionSessions(projectPath: project.path).first { $0.id == id }
                if let last, check(last) { return last }
                try await Task.sleep(for: .milliseconds(100))
            }
            let screen = await sessions.tmux.screen(id) ?? "(no screen)"
            Issue.record("timed out waiting for \(what); last: \(String(describing: last))\nscreen:\n\(screen)")
            throw CancellationError()
        }

        func finish() async {
            await sessions.tmux.killServer()
            // tmux can leave its socket file behind.
            let folder = (ProcessInfo.processInfo.environment["TMUX_TMPDIR"] ?? "/tmp") + "/tmux-\(getuid())"
            try? FileManager.default.removeItem(atPath: folder + "/" + sessions.tmux.socket)
            try? FileManager.default.removeItem(at: root)
        }
    }

    func fixture(trustsProjectFolders: Bool = false) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-sessions-\(UUID().uuidString)")
        let project = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        // The fake keeps its transcripts in root/claude, as Claude Code would in ~/.claude.
        let sessions = Sessions(
            stateDirectory: root.appendingPathComponent("state"),
            tmuxSocket: "lnxbenchd-test-\(UUID().uuidString.prefix(8))",
            claudeCommand: "python3 \(shellQuote(Self.fake))",
            claudeHome: root.appendingPathComponent("claude"), trustsProjectFolders: trustsProjectFolders)
        return Fixture(sessions: sessions, project: project, root: root)
    }

    /// Runs `body`, then ends the test's tmux server and removes its files.
    func withFixture(trustsProjectFolders: Bool = false, _ body: (Fixture) async throws -> Void) async throws {
        let f = try fixture(trustsProjectFolders: trustsProjectFolders)
        do {
            try await body(f)
        } catch {
            await f.finish()
            throw error
        }
        await f.finish()
    }

    /// What the fake was told before it started, from its startup picker.
    func startupAnswer(_ f: Fixture) -> String? {
        try? String(contentsOf: f.project.appendingPathComponent(".fake-startup-answer"), encoding: .utf8)
    }

    @Test func theTrustQuestionIsACard() async throws {
        try await withFixture { f in
            try "trust".write(to: f.project.appendingPathComponent(".fake-startup"), atomically: true, encoding: .utf8)
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            let asking = try await f.waitFor(id, "the trust question") { $0.questions != nil }
            #expect(asking.activity == .waiting)
            #expect(asking.questions?.first?.question == "Do you trust the files in \(Paths.abbreviatingHome(f.project.path))?")
            #expect(asking.replyProblem == "Claude Code is asking whether to trust this folder. Answer that first.")
            #expect(await f.sessions.answerQuestions([CompanionAnswer(selected: [0])], in: id) == nil)
            _ = try await f.waitFor(id, "Claude to be ready") { $0.canReply }
            #expect(startupAnswer(f) == "Yes, I trust this folder")
        }
    }

    @Test func aStartupPickerItDoesNotKnowIsACardToo() async throws {
        try await withFixture { f in
            try "other".write(to: f.project.appendingPathComponent(".fake-startup"), atomically: true, encoding: .utf8)
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            let asking = try await f.waitFor(id, "the picker") { $0.questions != nil }
            let question = try #require(asking.questions?.first)
            #expect(question.question == "Pick a colour for the fake\n\nIt only asks once.")
            #expect(question.options.map(\.label) == ["Red", "Green", "Blue"])
            #expect(question.options.map(\.description) == ["Warm", nil, "Cool"])
            #expect(asking.replyProblem == "Claude Code is asking a question in its terminal. Answer that first.")
            #expect(await f.sessions.answerQuestions([CompanionAnswer(selected: [2])], in: id) == nil)
            _ = try await f.waitFor(id, "Claude to be ready") { $0.canReply }
            #expect(startupAnswer(f) == "3. Blue")
        }
    }

    /// A notice Claude Code puts up after a turn, in place of its message
    /// box: a card, not a message typed into it as a pick.
    @Test func aNoticeAfterATurnIsACard() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "notice")
            let asking = try await f.waitFor(id, "the notice") { $0.questions != nil }
            let question = try #require(asking.questions?.first)
            #expect(question.question == "Autocompact now defaults to 400k tokens\n\nAuto will now compact sooner.")
            #expect(question.options.map(\.label) == ["Apply (all models)", "Apply (Haiku only)", "Keep 1M"])
            #expect(asking.activity == .waiting)
            #expect(!asking.canReply)
            #expect(await f.sessions.answerQuestions([CompanionAnswer(selected: [2])], in: id) == nil)
            _ = try await f.waitFor(id, "the message box back") { $0.canReply && $0.questions == nil }
            let answer = try? String(contentsOf: f.project.appendingPathComponent(".fake-notice-answer"), encoding: .utf8)
            #expect(answer == "Keep 1M")
        }
    }

    /// A command that opens a panel only the terminal shows: closed again,
    /// and the sender told why (upstream's `TerminalPanels`).
    @Test func aCommandThatOpensAPanelIsClosedAndExplained() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            _ = try await f.waitFor(id, "Claude to be ready") { $0.canReply }
            let problem = try #require(await f.sessions.reply("/panel", to: id))
            #expect(problem.hasPrefix("/panel opens a panel in the terminal"))
            let screen = await f.sessions.tmux.screen(id) ?? ""
            #expect(ClaudeTerminalDriver().openPanel(in: screen) == nil)
            #expect(ClaudeTerminalDriver().messageBox(in: screen) != nil)
        }
    }

    /// A panel left open over the message box doesn't stop a message: it's
    /// closed first, and the message reaches Claude.
    @Test func aPanelInTheWayIsClosedBeforeAMessage() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            _ = try await f.waitFor(id, "Claude to be ready") { $0.canReply }
            #expect(await f.sessions.tmux.paste("/panel", in: id))
            try? await Task.sleep(for: .milliseconds(200))
            #expect(await f.sessions.tmux.press([.returnKey], in: id))
            let open = try await f.waitFor(id, "the panel") { _ in true }
            #expect(open.canReply)
            #expect(await f.sessions.reply("hello", to: id) == nil)
            _ = try await f.waitFor(id, "the reply") { $0.summary == "You said: hello" }
        }
    }

    /// Another device's view of the terminal: the screen as rows, keys
    /// typed into it, and scrolling back, put right once nobody watches.
    @Test func theTerminalCanBeShownAndTypedIn() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            _ = try await f.waitFor(id, "Claude to be ready") { $0.canReply }
            #expect(await f.sessions.watchTerminal(id))
            #expect(await !f.sessions.watchTerminal(UUID()))
            let screen = try #require(await f.sessions.terminalScreen(id))
            #expect(screen.columns > 0 && !screen.rows.isEmpty)
            #expect(screen.rows.contains { $0.hasPrefix("❯") })
            #expect(screen.rows.allSatisfy { !$0.hasSuffix(" ") })
            #expect(screen.cursor != nil)

            await f.sessions.terminalInput(.typed("hi there"), in: id)
            await f.sessions.terminalInput(.key(TerminalKey(.named(.returnKey))), in: id)
            _ = try await f.waitFor(id, "the reply") { $0.summary == "You said: hi there" }

            await f.sessions.terminalInput(.scroll(lines: 3), in: id)
            let scrolled = try #require(await f.sessions.terminalScreen(id))
            #expect(scrolled.cursor == nil)
            await f.sessions.unwatchTerminal(id)
            let back = try #require(await f.sessions.terminalScreen(id))
            #expect(back.cursor != nil)
        }
    }

    @Test func trustProjectFoldersSaysYesForYou() async throws {
        try await withFixture(trustsProjectFolders: true) { f in
            try "trust".write(to: f.project.appendingPathComponent(".fake-startup"), atomically: true, encoding: .utf8)
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            _ = try await f.waitFor(id, "Claude to be ready") { $0.canReply }
            #expect(startupAnswer(f) == "Yes, I trust this folder")
        }
    }

    @Test func aTabStartsWithItsPromptAndFinishes() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "hello there")
            let done = try await f.waitFor(id, "the turn to finish") { $0.activity == .done }
            // Without Claude Code's ✳ in front.
            #expect(done.title == "Claude Code")
            #expect(done.prompt == "hello there")
            #expect(done.summary == "You said: hello there")
            #expect(done.model == "Fake 1")
            #expect(done.contextTokens == 2034)
            #expect(done.contextWindow == 200_000)
            #expect(done.note == "You said: hello there")
            #expect(done.canReply)

            // Its conversation, as the app's parser reads it.
            let path = try #require(await f.sessions.transcriptPath(id))
            let opening = await TranscriptStreamer().opening(tabID: id, path: path)
            #expect(opening.messages.map(\.text) == ["hello there", "You said: hello there"])

            // Once someone has read it, it's no longer news.
            await f.sessions.markSeen(id)
            _ = try await f.waitFor(id, "idle after being seen") { $0.activity == .idle }
        }
    }

    @Test func repliesAreTypedAndPermissionIsAnswered() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            _ = try await f.waitFor(id, "the session to start") { $0.canReply }

            #expect(await f.sessions.reply("please ask first", to: id) == nil)
            let asking = try await f.waitFor(id, "the permission question") { $0.activity == .waiting }
            #expect(asking.isAllowOrDeny)
            #expect(asking.question == "Claude needs your permission to use Bash")
            #expect(asking.command == "touch made-by-fake")
            #expect(!asking.canReply)
            #expect(await f.sessions.reply("not now", to: id) == "Claude is asking for permission. Allow or deny it first.")

            #expect(await f.sessions.answer(allow: true, in: id) == nil)
            let ran = try await f.waitFor(id, "the allowed command") { $0.summary == "Ran it." }
            #expect(ran.activity == .done)

            #expect(await f.sessions.reply("ask again", to: id) == nil)
            _ = try await f.waitFor(id, "the second question") { $0.isAllowOrDeny }
            #expect(await f.sessions.answer(allow: false, in: id) == nil)
            _ = try await f.waitFor(id, "the denial") { $0.summary == "Denied." }
            #expect(await f.sessions.answer(allow: true, in: id) == "Claude isn't asking for permission right now.")
        }
    }

    /// As upstream: a Claude killed from outside starts again in its tab,
    /// picking its conversation up; one you quit doesn't.
    @Test func aKilledClaudeStartsAgainAndOneThatQuitDoesNot() async throws {
        try await withFixture { f in
            await f.sessions.setRestartAfter(0.5)
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "before")
            let first = try await f.waitFor(id, "the first turn") { $0.activity == .done && $0.summary == "You said: before" }
            #expect(first.summary != nil)
            let transcript = try #require(await f.sessions.transcriptPath(id))
            try await Task.sleep(for: .seconds(0.6))
            let pid = try #require(await f.sessions.tmux.panes()?[id]?.pid)
            kill(pid, SIGKILL)
            // Back in the same tab, in the same conversation.
            let back = try await f.waitFor(id, "Claude to start again") { $0.canReply && $0.summary == nil }
            #expect(back.id == id)
            #expect(await f.sessions.tmux.panes()?[id]?.pid != pid)
            #expect(await f.sessions.reply("after", to: id) == nil)
            _ = try await f.waitFor(id, "a turn after starting again") { $0.summary == "You said: after" }
            #expect(await f.sessions.transcriptPath(id) == transcript)

            // Quitting signs off first, so the tab goes.
            #expect(await f.sessions.reply("exit", to: id) == nil)
            for _ in 0..<50 where await f.sessions.has(id) {
                await f.sessions.refresh(force: true)
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(await !f.sessions.has(id))
        }
    }

    @Test func multiLineRepliesArriveWhole() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            _ = try await f.waitFor(id, "the session to start") { $0.canReply }
            // Pasted, not typed: the fake reads the line break as Return, so a
            // whole first line here means the paste kept to one message's worth.
            #expect(await f.sessions.reply("it's a \"quoted\" $HOME `reply`", to: id) == nil)
            let done = try await f.waitFor(id, "the reply") { $0.summary != nil }
            // In plain words, and as written in `closing`.
            #expect(done.summary == "You said: it's a \"quoted\" $HOME reply")
            #expect(done.closing == "You said: it's a \"quoted\" $HOME `reply`")
        }
    }

    @Test func picturesGoInAsPathsBeforeTheWords() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            _ = try await f.waitFor(id, "the session to start") { $0.canReply }
            let png = try #require(await PictureTests.image("png"))
            #expect(await f.sessions.reply("describe it", images: [png], to: id) == nil)
            let done = try await f.waitFor(id, "the reply") { $0.summary != nil }
            // What the fake read: the escaped path, a space, the words.
            let said = try #require(done.summary)
            let path = f.root.appendingPathComponent("state/attached-images").path.replacingOccurrences(of: " ", with: "\\ ")
            #expect(said.hasPrefix("You said: \(path)/Attached\\ image\\ "))
            #expect(said.hasSuffix(".png describe it"))
            #expect(
                await f.sessions.reply("", images: [Data("nope".utf8)], to: id)
                    == "Couldn't read that picture. PNG, JPEG, GIF and WebP work.")
            #expect(await f.sessions.reply("  ", images: [], to: id) == "Nothing to send.")
        }
    }

    @Test func thePermissionModeIsSteppedTo() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            // The session file comes with its first hook, a moment before its screen.
            let ready = try await f.waitFor(id, "the session to start") { $0.canReply && $0.permissionMode != nil }
            #expect(ready.permissionMode == "manual")
            #expect(await f.sessions.setPermissionMode(.plan, in: id) == nil)
            _ = try await f.waitFor(id, "plan mode") { $0.permissionMode == "plan" }
            #expect(await f.sessions.setPermissionMode(.plan, in: id) == nil)
            #expect(await f.sessions.setPermissionMode(.manual, in: id) == nil)
            _ = try await f.waitFor(id, "manual mode") { $0.permissionMode == "manual" }
            // The fake has no bypass: a full round, then a clear answer.
            #expect(
                await f.sessions.setPermissionMode(.bypass, in: id)
                    == "Bypass permissions is only available when Claude starts with it, like claude --dangerously-skip-permissions.")
            _ = try await f.waitFor(id, "back where it was") { $0.permissionMode == "manual" }
        }
    }

    @Test func queuedMessagesAreTakenBackAndSentNow() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "something slow")
            _ = try await f.waitFor(id, "work") { $0.activity == .working }
            // Messages sent while it works wait in Claude Code's queue.
            #expect(await f.sessions.reply("first", to: id) == nil)
            #expect(await f.sessions.reply("second\nwith a second line", to: id) == nil)
            let path = try #require(await f.sessions.transcriptPath(id))
            let streamer = TranscriptStreamer(options: .init(keepsQueue: true))
            try await waitUntil("both queued") {
                await streamer.opening(tabID: id, path: path).messages.filter { $0.queue == .added }.count == 2
            }
            // Take them back, keep only the second.
            #expect(
                await f.sessions.takeBackQueue(
                    queued: ["first", "second\nwith a second line"], keep: ["second\nwith a second line"], in: id) == nil)
            try await waitUntil("the second queued again") {
                let messages = await streamer.poll(tabID: id, path: path)?.messages ?? []
                return messages.contains { $0.queue == .added && $0.text.hasPrefix("second") }
            }
            #expect(await f.sessions.sendQueueNow(id) == nil)
            let read = try await f.waitFor(id, "the queue read now") { $0.summary != nil }
            #expect(read.summary == "You said: something slow" || read.summary?.hasPrefix("Read now: second") == true)
            _ = try await f.waitFor(id, "the queue read now") { $0.summary?.hasPrefix("Read now: second") == true }
            #expect(await f.sessions.sendQueueNow(id) == "Claude already read those messages.")
            #expect(await f.sessions.takeBackQueue(queued: ["x"], keep: [], in: id) == "Claude already read those messages.")
        }
    }

    func waitUntil(_ what: String, _ check: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("timed out waiting for \(what)")
        throw CancellationError()
    }

    @Test func subagentsAreReported() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "use an agent")
            let done = try await f.waitFor(id, "the agent's turn") { $0.summary == "The agent looked around." }
            let agent = try #require(done.agents?.first)
            #expect(agent.toolUseID == "toolu_fake1")
            #expect(agent.description == "Look around")
            #expect(agent.type == "Explore")
            #expect(agent.isFinished && agent.steps == 1)
        }
    }

    @Test func thePlansUsageComesFromTheStatusLine() async throws {
        try await withFixture { f in
            #expect(await f.sessions.planUsage() == nil)
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "hi")
            _ = try await f.waitFor(id, "the turn") { $0.activity == .done }
            try await waitUntil("the status line") { await f.sessions.planUsage() != nil }
            let usage = try #require(await f.sessions.planUsage())
            #expect(usage.limits.map(\.id) == ["five_hour", "seven_day"])
            #expect(usage.limits.map(\.percent) == [12.5, 40])
            #expect(usage.limits.first?.resetsAt == Date(timeIntervalSince1970: 1795000000))
        }
    }

    @Test func questionsAreAnsweredWithTheirKeys() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "a question please")
            let asking = try await f.waitFor(id, "the question") { $0.questions != nil }
            #expect(asking.questions?.first?.options.map(\.label) == ["Red", "Blue"])
            #expect(asking.question == "Pick a colour")
            #expect(!asking.isAllowOrDeny)
            #expect(await f.sessions.answerQuestions([CompanionAnswer(selected: [1])], in: id) == nil)
            _ = try await f.waitFor(id, "the answer") { $0.summary == "You picked 2." }
        }
    }

    @Test func anEscInTheTerminalItselfEndsTheTurn() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "something slow")
            _ = try await f.waitFor(id, "work") { $0.activity == .working }
            // As if someone attached to the tab and pressed Esc there: no
            // hook runs, only the transcript notes it.
            #expect(await f.sessions.tmux.press([.escape], in: id))
            let over = try await f.waitFor(id, "the turn to end") { $0.activity != .working }
            #expect(over.canReply)
        }
    }

    @Test func anInterruptEndsTheTurn() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "something slow")
            _ = try await f.waitFor(id, "work") { $0.activity == .working }
            #expect(await f.sessions.interrupt(id) == nil)
            _ = try await f.waitFor(id, "the interrupt") { $0.activity != .working }
            #expect(await f.sessions.interrupt(id) == "Claude isn't working on anything right now.")
        }
    }

    @Test func closingOrExitingEndsTheTab() async throws {
        try await withFixture { f in
            let closed = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            let exits = try await f.sessions.start(projectPath: f.project.path, prompt: nil)
            _ = try await f.waitFor(exits, "the session to start") { $0.canReply }
            #expect(await f.sessions.companionSessions(projectPath: f.project.path).map(\.id) == [closed, exits])

            #expect(await f.sessions.close(closed))
            #expect(await f.sessions.reply("exit", to: exits) == nil)
            let deadline = Date.now.addingTimeInterval(10)
            while Date.now < deadline {
                await f.sessions.refresh(force: true)
                if await f.sessions.companionSessions(projectPath: f.project.path).isEmpty { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(await f.sessions.companionSessions(projectPath: f.project.path).isEmpty)
            #expect(await f.sessions.tmux.panes() == [:])
        }
    }

    @Test func pastConversationsAreListedAndResumed() async throws {
        try await withFixture { f in
            #expect(await f.sessions.pastSessions(projectPath: f.project.path).isEmpty)
            let first = try await f.sessions.start(projectPath: f.project.path, prompt: "the first thing")
            _ = try await f.waitFor(first, "the first turn") { $0.activity == .done }
            #expect(await f.sessions.reply("and a second", to: first) == nil)
            _ = try await f.waitFor(first, "the second turn") { $0.summary == "You said: and a second" }

            let listed = await f.sessions.pastSessions(projectPath: f.project.path)
            #expect(listed.count == 1)
            let past = try #require(listed.first)
            #expect(past.firstPrompt == "the first thing")
            #expect(past.lastPrompt == "and a second")
            // Open in a tab right now: resuming goes to that tab.
            #expect(past.openTabID == first)
            #expect(try await f.sessions.resume(projectPath: f.project.path, sessionID: past.id) == first)

            #expect(await f.sessions.close(first))
            #expect(await f.sessions.pastSessions(projectPath: f.project.path).first?.openTabID == nil)
            let resumed = try await f.sessions.resume(projectPath: f.project.path, sessionID: past.id)
            #expect(resumed != first)
            _ = try await f.waitFor(resumed, "the resumed session") { $0.canReply }
            // The same conversation, earlier turns and all.
            let path = try #require(await f.sessions.transcriptPath(resumed))
            let opening = await TranscriptStreamer().opening(tabID: resumed, path: path)
            #expect(opening.messages.map(\.text).prefix(2) == ["the first thing", "You said: the first thing"])
            #expect(await f.sessions.reply("one more", to: resumed) == nil)
            _ = try await f.waitFor(resumed, "a turn after resuming") { $0.summary == "You said: one more" }
            #expect(await f.sessions.pastSessions(projectPath: f.project.path).map(\.lastPrompt) == ["one more"])

            // Only this project's conversations, and nothing that isn't a session id.
            for bad in [UUID().uuidString, "../x", "a b", "", "x;rm -rf ~"] {
                await #expect(throws: Sessions.ResumeProblem.notFound) {
                    try await f.sessions.resume(projectPath: f.project.path, sessionID: bad)
                }
            }
            let other = f.root.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            await #expect(throws: Sessions.ResumeProblem.notFound) {
                try await f.sessions.resume(projectPath: other.path, sessionID: past.id)
            }
        }
    }

    @Test func tabsAreFoundAgainAfterARestart() async throws {
        try await withFixture { f in
            let id = try await f.sessions.start(projectPath: f.project.path, prompt: "hi")
            _ = try await f.waitFor(id, "the turn") { $0.activity == .done }
            // A new lnxbenchd on the same state and tmux server.
            let again = Sessions(
                stateDirectory: f.root.appendingPathComponent("state"), tmuxSocket: f.sessions.tmux.socket,
                claudeCommand: f.sessions.claudeCommand)
            await again.refresh(force: true)
            let found = await again.companionSessions(projectPath: f.project.path)
            #expect(found.map(\.id) == [id])
            #expect(found.first?.summary == "You said: hi")
        }
    }
}
