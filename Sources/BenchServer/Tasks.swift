import BenchCore
import Foundation

/// Splitting one message into tasks for several projects, and starting an
/// agent on its own branch for each (`sendTasks`, D-018). After upstream's
/// `TaskSplitter`, `AgentRunner` and `AgentLauncher.startAll`; Linear
/// tickets aren't picked up. The split is one short Haiku request, which
/// uses the plan like any other.
enum TaskSplitter {
    struct Failure: Error {
        var message: String
    }

    /// The configured projects that are git repositories, each with a
    /// line about it from its README or CLAUDE.md, for Claude to choose from.
    static func projects(_ configured: [Config.ProjectConfig]) -> [SplitProject] {
        configured.compactMap { project in
            let url = URL(fileURLWithPath: project.path)
            guard FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) else { return nil }
            // The first file with a usable paragraph, so a bare README
            // doesn't hide CLAUDE.md.
            let summary =
                ["README.md", "CLAUDE.md"].lazy
                .compactMap { head(of: url.appendingPathComponent($0)) }
                .map { TaskSplit.brief(fromMarkdown: $0) }
                .first { !$0.isEmpty } ?? ""
            return SplitProject(id: Projects.id(for: project.path), name: project.name ?? url.lastPathComponent, summary: summary)
        }
    }

    /// The first 16 KB of a file, or nil if it can't be read.
    private static func head(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16 * 1024) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The tasks Claude makes of a message, with branch names no project
    /// already has. `launch` turns `claude`'s arguments into the command
    /// to run; `folder` is where it runs (nothing is written there).
    static func split(
        _ message: String, projects: [SplitProject], paths: [UUID: String], launch: [String], folder: URL, timeout: TimeInterval = 60
    ) async -> Result<[DraftTask], Failure> {
        let reply = await Task.detached(priority: .userInitiated) {
            oneShot(
                TaskSplit.input(message: message, projects: projects), instructions: TaskSplit.instructions, launch: launch,
                folder: folder, timeout: timeout)
        }.value
        let text: String
        switch reply {
        case .success(let value): text = value
        case .failure(let failure): return .failure(failure)
        }
        let tasks: [DraftTask]
        do { tasks = try TaskSplit.parse(text, projects: projects) } catch {
            return .failure(Failure(message: "Claude's answer couldn't be read. Try again."))
        }
        var existing: [UUID: Set<String>] = [:]
        for id in Set(tasks.compactMap(\.projectID)) {
            if let path = paths[id] { existing[id] = await existingBranches(path) }
        }
        return .success(TaskSplit.uniquingBranches(tasks, existing: existing))
    }

    static func existingBranches(_ path: String) async -> Set<String> {
        let output = await Git.run(["-C", path, "for-each-ref", "--format=%(refname:short)", "refs/heads"])
        return Set((output ?? "").split(separator: "\n").map(String.init))
    }

    /// One `claude -p` request with no tools, no settings and no session
    /// saved, as upstream's `ClaudeBackground.oneShot` and `AgentRunner.run`.
    static func oneShot(_ input: String, instructions: String, launch: [String], folder: URL, timeout: TimeInterval) -> Result<
        String, Failure
    > {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch[0])
        process.arguments =
            Array(launch.dropFirst()) + [
                "-p", "--model", "haiku", "--no-session-persistence", "--tools", "",
                "--strict-mcp-config", "--setting-sources", "", "--system-prompt", instructions,
                "--output-format", "json",
            ]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        process.currentDirectoryURL = folder
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("BENCH_") { environment[key] = nil }
        // Each call is a one-off, so nothing would ever read the cache back.
        environment["DISABLE_PROMPT_CACHING"] = "1"
        process.environment = environment
        let inputPipe = Pipe(), output = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .failure(Failure(message: "Claude Code couldn't start.")) }
        try? inputPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try? inputPipe.fileHandleForWriting.close()
        let timedOut = TimedOut()
        let timer = DispatchWorkItem {
            guard process.isRunning else { return }
            timedOut.set()
            // SIGKILL: a process lnxbenchd starts may have SIGTERM blocked.
            kill(process.processIdentifier, SIGKILL)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timer.cancel()
        if timedOut.isSet { return .failure(Failure(message: "Claude took too long to answer. Try again.")) }
        let printed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationReason == .exit, process.terminationStatus == 0, let reply = reply(in: printed), !reply.isError
        else {
            return .failure(
                Failure(message: "Claude couldn't split your message. Check Claude Code is signed in on this host, then try again."))
        }
        return reply.text.isEmpty ? .failure(Failure(message: "Claude's answer couldn't be read. Try again.")) : .success(reply.text)
    }

    /// Claude Code's result in what was printed: the whole of it, or its
    /// last line, after whatever the shell's startup files printed first.
    static func reply(in printed: String) -> BackgroundReply? {
        if let whole = BackgroundReply.parse(printed) { return whole }
        for line in printed.split(separator: "\n").reversed() {
            if let reply = BackgroundReply.parse(String(line)) { return reply }
        }
        return nil
    }

    private final class TimedOut: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }
}
