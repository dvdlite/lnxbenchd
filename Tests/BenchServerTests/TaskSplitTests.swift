import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// Splitting a message into tasks, against a stand-in for `claude -p`.
@Suite(.serialized) struct TaskSplitTests {
    @Test func aMessageIsSplitIntoTasksWithFreeBranchNames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-tasks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("app"), notes = root.appendingPathComponent("notes"),
            plain = root.appendingPathComponent("plain")
        for folder in [app, notes, plain] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for folder in [app, notes] {
            _ = await Git.run(["-C", folder.path, "init", "-q", "-b", "main"])
            _ = await Git.run([
                "-C", folder.path, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "x",
            ])
        }
        try "# App\n\nA small web app for recipes.\n".write(to: app.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        // A branch the first task would want is taken already.
        _ = await Git.run(["-C", app.path, "branch", "fix/login-button"])

        let projects = TaskSplitter.projects([
            .init(path: app.path, name: nil), .init(path: notes.path, name: "Notes"), .init(path: plain.path, name: nil),
        ])
        #expect(projects.map(\.name) == ["app", "Notes"])
        #expect(projects.first?.summary == "A small web app for recipes.")

        let reply =
            #"{"tasks":[{"project":"app","unsure":null,"prompt":"Fix the login button","source":"fix the login button"},{"project":"Notes","unsure":null,"prompt":"Add tags","source":"tags in notes"},{"project":null,"unsure":"Could be either.","prompt":"Speed it up","source":"speed it up"}]}"#
        let claude = root.appendingPathComponent("claude")
        let envelope = #"{"type":"result","is_error":false,"result":\#(String(data: try JSONEncoder().encode(reply), encoding: .utf8)!)}"#
        try "#!/bin/sh\ncat > '\(root.path)/input'\nprintf '%s\\n' '\(envelope)'\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)

        let paths = Dictionary(uniqueKeysWithValues: [(Projects.id(for: app.path), app.path), (Projects.id(for: notes.path), notes.path)])
        let tasks = try await TaskSplitter.split(
            "fix the login button, tags in notes, and speed it up", projects: projects, paths: paths, launch: ["/bin/sh", claude.path],
            folder: root.appendingPathComponent("one-shot")
        ).get()
        #expect(tasks.map(\.prompt) == ["Fix the login button", "Add tags", "Speed it up"])
        #expect(tasks[0].projectID == Projects.id(for: app.path))
        #expect(tasks[0].branch == "fix/login-button-2")
        #expect(tasks[2].projectID == nil && tasks[2].unsure == "Could be either.")
        // Claude got the message and the projects on its input.
        let input = try String(contentsOf: root.appendingPathComponent("input"), encoding: .utf8)
        #expect(input.hasPrefix("Message:\nfix the login button"))
        #expect(input.contains("- app: A small web app for recipes."))
    }

    /// What a shell's .bashrc prints (a greeting, say) comes before Claude's answer.
    @Test func whatTheShellPrintsFirstIsSkipped() {
        let printed = "Welcome to buildbox\n  some {braces} here\n" + #"{"type":"result","is_error":false,"result":"ok"}"#
        #expect(TaskSplitter.reply(in: printed)?.text == "ok")
        #expect(TaskSplitter.reply(in: "nothing useful") == nil)
    }

    @Test func aFailedRunSaysSo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-tasks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let claude = root.appendingPathComponent("claude")
        try "#!/bin/sh\necho 'Not logged in' >&2\nexit 1\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        let result = await TaskSplitter.split("anything", projects: [], paths: [:], launch: ["/bin/sh", claude.path], folder: root)
        guard case .failure(let failure) = result else { Issue.record("expected a failure"); return }
        #expect(failure.message.contains("signed in"))
    }
}
