import BenchCore
import Foundation
import Testing
@testable import BenchServer

// From upstream's BenchTests/HookReplay.swift and ClaudeSessionGoldenTests.swift
// (`ClaudeHookReplayGoldenTests`). lnxbenchd: the state goes to a folder of
// its own and is read with `StateReader`; the goldens are upstream's,
// unchanged, so this checks the copied hooks and reader against upstream.

/// Puts recorded hook payloads through an agent's hook commands, one at a
/// time, and writes down what the tab's state says and what the watcher
/// reads back after each. `fire` runs one payload's hooks.
enum HookReplay {
    private static func describe(_ details: AgentDetails?) -> [String] {
        guard let details else { return ["  (nothing)"] }
        var lines: [String] = []
        func add(_ name: String, _ value: String?) { if let value { lines.append("  \(name): \(value.replacingOccurrences(of: "\n", with: "⏎"))") } }
        add("state", details.state?.rawValue)
        add("prompt", details.prompt)
        add("tool", details.toolName)
        add("action", details.action)
        add("plain action", details.plainAction)
        add("command", details.command)
        add("question", details.question)
        add("question kind", details.questionKind)
        add("allow or deny", details.isAllowOrDeny ? "yes" : nil)
        add("picker", details.questions.map { questions in
            questions.map { "\($0.question) [\($0.options.map(\.label).joined(separator: ", "))]" }.joined(separator: "; ")
        })
        add("summary", details.summary)
        add("start model", details.startModel)
        add("switched model", details.switchedModel)
        add("compacting", details.isCompacting ? "yes" : nil)
        add("transcript", details.transcriptPath)
        return lines
    }

    static func run(_ payloads: [[String: Any]], named session: String,
                    fire: ([String: Any], [String: String]) throws -> Void) throws -> String {
        let tab = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-replay-\(UUID().uuidString)")
        let stateFolder = root.appendingPathComponent("claude-state")
        let stateFile = stateFolder.appendingPathComponent(tab.uuidString)
        let sessionFile = root.appendingPathComponent("session.json")
        try FileManager.default.createDirectory(at: stateFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = ["BENCH_STATE_FILE": stateFile.path, "BENCH_SESSION_FILE": sessionFile.path, "PATH": "/usr/bin:/bin"]

        let reader = StateReader()
        var text = ""
        var last: [String] = []
        for var payload in payloads {
            // A transcript that isn't on this Mac: the watcher would read
            // the real one for a summary, and it's only on the Mac that
            // recorded it.
            payload["transcript_path"] = "/recorded/\(session).jsonl"
            try fire(payload, environment)
            let read = reader.read(folder: stateFolder)[tab]
            let event = payload["hook_event_name"] as? String ?? "?"
            let detail = (payload["tool_name"] ?? payload["notification_type"] ?? payload["source"] ?? payload["reason"]) as? String
            text += "\(event)\(detail.map { " (\($0))" } ?? "")"
                + "  session file: \(FileManager.default.fileExists(atPath: sessionFile.path) ? "yes" : "no")\n"
            let now = describe(read)
            if now != last { text += now.joined(separator: "\n") + "\n" }
            last = now
        }
        return text
    }
}

/// Every hook payload from a recorded session, put through Workbench's
/// real hook commands in a shell, the way Claude Code runs them. After
/// each one, what the tab's state says and what the watcher reads back.
struct ClaudeHookReplayGoldenTests {
    /// What a payload is matched against, per event, when a hook has a matcher.
    private func matched(_ event: String, _ payload: [String: Any]) -> String {
        switch event {
        case "PreToolUse", "PostToolUse": payload["tool_name"] as? String ?? ""
        case "Notification": payload["notification_type"] as? String ?? ""
        case "SessionEnd": payload["reason"] as? String ?? ""
        case "SessionStart": payload["source"] as? String ?? ""
        default: ""
        }
    }

    /// Runs the event's hooks from `ClaudeHooks.hooks` on one payload.
    private func fire(_ payload: [String: Any], environment: [String: String]) throws {
        let event = try #require(payload["hook_event_name"] as? String)
        let hooks = try #require(ClaudeHooks.hooks["hooks"] as? [String: Any])
        let input = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        for group in hooks[event] as? [[String: Any]] ?? [] {
            if let matcher = group["matcher"] as? String,
               matched(event, payload).wholeMatch(of: try Regex(matcher)) == nil { continue }
            for hook in group["hooks"] as? [[String: Any]] ?? [] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", try #require(hook["command"] as? String)]
                process.environment = environment
                let stdin = Pipe()
                process.standardInput = stdin
                process.standardOutput = FileHandle.nullDevice
                try process.run()
                // lnxbenchd: a hook that doesn't read its input may exit first; that's no failure.
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try stdin.fileHandleForWriting.close()
                process.waitUntilExit()
            }
        }
    }

    @Test(arguments: ["tools", "interactive", "parallel-questions"])
    func aRecordedSessionsHooks(session: String) throws {
        let text = try HookReplay.run(try Golden.entries("claude/hooks/\(session).jsonl"), named: session) { payload, environment in
            try fire(payload, environment: environment)
        }
        try Golden.check(text, "claude/\(session).hooks.txt")
    }
}

/// After upstream's BenchTests/Golden.swift: the recorded sessions are
/// BenchCore's copy of BenchKit's fixtures, the goldens are here.
enum Golden {
    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    static let fixtures = folder.deletingLastPathComponent().appendingPathComponent("BenchCoreTests/Fixtures")

    static func entries(_ path: String) throws -> [[String: Any]] {
        try Data(contentsOf: fixtures.appendingPathComponent(path)).split(separator: UInt8(ascii: "\n")).compactMap {
            try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
        }
    }

    static func check(_ text: String, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let saved = try String(contentsOf: folder.appendingPathComponent("Goldens").appendingPathComponent(name), encoding: .utf8)
        guard saved != text else { return }
        let was = saved.components(separatedBy: "\n"), now = text.components(separatedBy: "\n")
        let line = Array(zip(was, now)).firstIndex { $0 != $1 } ?? min(was.count, now.count)
        Issue.record("""
            \(name) no longer matches at line \(line + 1).
            was: \(line < was.count ? was[line] : "(end)")
            now: \(line < now.count ? now[line] : "(end)")
            """, sourceLocation: sourceLocation)
    }
}
