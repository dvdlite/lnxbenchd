import Foundation
import Testing
@testable import BenchServer

/// The status line step in lnxbenchd's Claude settings, run in a shell the
/// way Claude Code runs it.
struct StatusLineTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-status-\(UUID().uuidString)")

    func run(input: String, environment: [String: String]) async throws -> Subprocess.Result {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return await Subprocess.run(
            ["sh", "-c", ClaudeHooks.statusLineCommand], input: Data(input.utf8),
            environment: environment.merging(["PATH": "/usr/bin:/bin"]) { a, _ in a })
    }

    @Test func savesThePlansUsageAndRunsYourOwn() async throws {
        let file = root.appendingPathComponent("status.json").path
        let input = #"{"rate_limits":{"five_hour":{"used_percentage":3}},"model":{"id":"x"}}"#
        let result = try await run(input: input, environment: ["BENCH_STATUS_FILE": file, "BENCH_USER_STATUS_LINE": "cat; echo ' mine'"])
        #expect(try String(contentsOfFile: file, encoding: .utf8) == input)
        #expect(result.output == input + " mine")
    }

    @Test func leavesTheFileAloneWithoutUsage() async throws {
        let file = root.appendingPathComponent("status.json").path
        let result = try await run(input: #"{"model":{"id":"x"}}"#, environment: ["BENCH_STATUS_FILE": file])
        #expect(!FileManager.default.fileExists(atPath: file))
        #expect(result.output.isEmpty && result.status == 0)
    }

    @Test func yourStatusLineIsFoundAsClaudeCodeWould() throws {
        let home = root.appendingPathComponent("claude"), project = root.appendingPathComponent("proj/.claude")
        for folder in [home, project] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        #expect(ClaudeHooks.userStatusLine(in: project.deletingLastPathComponent().path, home: home) == nil)
        try Data(#"{"statusLine":{"type":"command","command":"mine","padding":2}}"#.utf8).write(
            to: home.appendingPathComponent("settings.json"))
        #expect(ClaudeHooks.userStatusLine(in: project.deletingLastPathComponent().path, home: home)?["command"] as? String == "mine")
        try Data(#"{"statusLine":{"type":"command","command":"project's"}}"#.utf8).write(
            to: project.appendingPathComponent("settings.json"))
        #expect(ClaudeHooks.userStatusLine(in: project.deletingLastPathComponent().path, home: home)?["command"] as? String == "project's")
        let settings = ClaudeHooks.settings(userStatusLine: ["command": "mine", "padding": 2])
        let statusLine = try #require(settings["statusLine"] as? [String: Any])
        #expect(statusLine["command"] as? String == ClaudeHooks.statusLineCommand)
        #expect(statusLine["padding"] as? Int == 2)
        #expect(settings["hooks"] != nil)
    }
}
