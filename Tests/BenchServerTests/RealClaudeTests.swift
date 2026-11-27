import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// The real Claude Code, in a throwaway project: what the fake can't
/// show, like the trust question as tmux draws it. Costs plan usage, so
/// it only runs when asked: `LNXBENCHD_REAL_CLAUDE=1 swift test --filter RealClaude`.
/// `LNXBENCHD_REAL_CLAUDE_COMMAND` picks the command (default: Haiku, asking before tools).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LNXBENCHD_REAL_CLAUDE"] != nil))
struct RealClaudeTests {
    @Test func aShortSessionEndToEnd() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-real-\(UUID().uuidString.prefix(8))")
        let project = root.appendingPathComponent("throwaway")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        _ = await Git.run(["-C", project.path, "init", "-q"])
        let command =
            ProcessInfo.processInfo.environment["LNXBENCHD_REAL_CLAUDE_COMMAND"] ?? "claude --model haiku --permission-mode default"
        let sessions = Sessions(
            stateDirectory: root.appendingPathComponent("state"),
            tmuxSocket: "lnxbenchd-test-\(UUID().uuidString.prefix(8))", claudeCommand: command)
        func cleanUp() async {
            await sessions.tmux.killServer()
            let folder = (ProcessInfo.processInfo.environment["TMUX_TMPDIR"] ?? "/tmp") + "/tmux-\(getuid())"
            try? FileManager.default.removeItem(atPath: folder + "/" + sessions.tmux.socket)
            try? FileManager.default.removeItem(at: root)
        }
        func waitFor(_ id: UUID, _ what: String, timeout: TimeInterval = 90, _ check: (CompanionSession) -> Bool) async throws
            -> CompanionSession
        {
            let deadline = Date.now.addingTimeInterval(timeout)
            var last: CompanionSession?
            while Date.now < deadline {
                await sessions.refresh(force: true)
                last = await sessions.companionSessions(projectPath: project.path).first { $0.id == id }
                if let last, check(last) { return last }
                try await Task.sleep(for: .milliseconds(250))
            }
            let screen = await sessions.tmux.screen(id) ?? "(no screen)"
            Issue.record("timed out waiting for \(what); last: \(String(describing: last))\nscreen:\n\(screen)")
            throw CancellationError()
        }

        do {
            let id = try await sessions.start(projectPath: project.path, prompt: nil)
            // A new folder: Claude Code asks whether to trust it, on screen only.
            let trust = try await waitFor(id, "the trust question or the prompt") { $0.questions != nil || $0.canReply }
            print(
                "lnxbenchd real: after start: activity=\(trust.activity) questions=\(trust.questions?.first?.question ?? "-") problem=\(trust.replyProblem ?? "-")"
            )
            if trust.questions != nil {
                #expect(trust.activity == .waiting)
                #expect(trust.questions?.first?.options.first?.label == "Yes, I trust this folder")
                #expect(await sessions.answerQuestions([CompanionAnswer(selected: [0])], in: id) == nil)
            }
            let ready = try await waitFor(id, "Claude to be ready") { $0.canReply }
            print("lnxbenchd real: ready: title=\(ready.title) mode=\(ready.permissionMode ?? "-") model=\(ready.model ?? "-")")

            #expect(await sessions.reply("Reply with just the word pong, nothing else.", to: id) == nil)
            let pong = try await waitFor(id, "the reply") { $0.summary != nil && $0.activity != .working }
            print("lnxbenchd real: summary=\(pong.summary ?? "-") activity=\(pong.activity)")
            #expect(pong.summary?.lowercased().contains("pong") == true)

            // The plan's usage, from the status line after a reply. Only
            // subscription sign-ins get it, so this says what came, if anything.
            for _ in 0..<20 where await sessions.planUsage() == nil { try await Task.sleep(for: .milliseconds(250)) }
            let usage = await sessions.planUsage()
            print(
                "lnxbenchd real: plan usage: \(usage.map { $0.limits.map { "\($0.shortName) \(Int($0.percent))%" }.joined(separator: ", ") } ?? "none")"
            )
            print("lnxbenchd real: context: \(pong.contextTokens ?? -1) of \(pong.contextWindow ?? -1), model \(pong.model ?? "-")")

            // Modes, stepped with Shift-Tab and read off the screen.
            #expect(await sessions.setPermissionMode(.plan, in: id) == nil)
            let plan = try await waitFor(id, "plan mode", timeout: 10) { $0.permissionMode == "plan" }
            print("lnxbenchd real: mode now \(plan.permissionMode ?? "-")")
            #expect(await sessions.setPermissionMode(.manual, in: id) == nil)
            _ = try await waitFor(id, "manual mode", timeout: 10) { $0.permissionMode == "manual" }

            #expect(await sessions.reply("Use the Bash tool to run exactly: touch made-by-claude", to: id) == nil)
            let asking = try await waitFor(id, "the permission question") { $0.isAllowOrDeny || $0.summary != pong.summary }
            print("lnxbenchd real: asking: question=\(asking.question ?? "-") command=\(asking.command ?? "-")")
            #expect(asking.isAllowOrDeny)
            print("lnxbenchd real: screen while asking:\n\(await sessions.tmux.screen(id) ?? "-")")
            #expect(await sessions.answer(allow: true, in: id) == nil)
            try await Task.sleep(for: .seconds(2))
            print("lnxbenchd real: screen after allowing:\n\(await sessions.tmux.screen(id) ?? "-")")
            let ran = try await waitFor(id, "the command") {
                $0.activity != .working && $0.activity != .waiting && $0.summary != pong.summary
            }
            print("lnxbenchd real: after allowing: summary=\(ran.summary ?? "-")")
            #expect(FileManager.default.fileExists(atPath: project.appendingPathComponent("made-by-claude").path))

            // A picture, as the phone sends one (JPEG).
            let jpeg = try #require(await PictureTests.image("jpg"))
            #expect(await sessions.reply("What colour is this picture? Answer with one word.", images: [jpeg], to: id) == nil)
            var colour = try await waitFor(id, "the picture's colour") {
                $0.isAllowOrDeny || ($0.activity != .working && $0.summary != ran.summary)
            }
            if colour.isAllowOrDeny {
                // Claude may also ask to Read the picture's file, which is
                // outside the project: a fair question; allowed here.
                print("lnxbenchd real: picture: asked \(colour.action ?? "-")")
                #expect(await sessions.answer(allow: true, in: id) == nil)
                colour = try await waitFor(id, "the picture's colour") {
                    $0.activity != .working && $0.activity != .waiting && $0.summary != ran.summary
                }
            }
            print("lnxbenchd real: picture: summary=\(colour.summary ?? "-")")
            #expect(colour.summary?.lowercased().contains("red") == true)

            // The conversation as the app reads it.
            let path = try #require(await sessions.transcriptPath(id))
            let opening = await TranscriptStreamer(options: .init(keepsResults: true)).opening(tabID: id, path: path)
            print("lnxbenchd real: transcript: \(opening.messages.count) messages, roles \(opening.messages.map(\.role))")
            #expect(opening.messages.contains { $0.text.contains("pong") })

            // The queue: messages sent while it works, taken back, sent now.
            #expect(await sessions.reply("Use the Bash tool to run exactly: sleep 20", to: id) == nil)
            let sleeping = try await waitFor(id, "the sleep to be asked for or run") { $0.isAllowOrDeny || $0.activity == .working }
            if sleeping.isAllowOrDeny { #expect(await sessions.answer(allow: true, in: id) == nil) }
            try await Task.sleep(for: .seconds(2))
            #expect(await sessions.reply("Reply only with: queued one", to: id) == nil)
            try await Task.sleep(for: .milliseconds(500))
            #expect(await sessions.reply("Reply only with: queued two", to: id) == nil)
            try await Task.sleep(for: .milliseconds(800))
            print(
                "lnxbenchd real: queue: screen before taking back:\n\(await sessions.tmux.screen(id)?.split(separator: "\n").suffix(8).joined(separator: "\n") ?? "-")"
            )
            let takeBack = await sessions.takeBackQueue(
                queued: ["Reply only with: queued one", "Reply only with: queued two"],
                keep: ["Reply only with: queued two"], in: id)
            print("lnxbenchd real: queue: take back -> \(takeBack ?? "ok")")
            #expect(takeBack == nil)
            try await Task.sleep(for: .milliseconds(800))
            let now = await sessions.sendQueueNow(id)
            print("lnxbenchd real: queue: send now -> \(now ?? "ok")")
            #expect(now == nil)
            let afterQueue = try await waitFor(id, "the queue to be read") { $0.activity != .working && $0.activity != .waiting }
            let all = await TranscriptStreamer().opening(tabID: UUID(), path: path).messages
            let prompts = all.filter { $0.role == .user }.map(\.text)
            print("lnxbenchd real: queue: summary=\(afterQueue.summary ?? "-") prompts=\(prompts.suffix(3))")
            #expect(prompts.contains { $0.contains("queued two") })
            #expect(!prompts.contains { $0.contains("queued one") })

            #expect(await sessions.close(id))
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }
}
