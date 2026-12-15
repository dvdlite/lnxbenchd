import BenchCore
import Foundation

/// `/btw` side questions, one per Claude tab at a time (D-018).
///
/// After upstream's `SideQuestions`. Claude Code answers its own `/btw` in a
/// pop-up over the terminal and writes nothing to the transcript, so this
/// asks instead, with a one-off `claude -p` that resumes a copy of the
/// tab's conversation (`--fork-session`, `--no-session-persistence`: the
/// copy is never saved, so the tab's conversation and Resume never see it).
/// Claude is asked not to use tools; if it starts to call one anyway, the
/// run is killed at once, before the call can happen. Hooks are off, so
/// lnxbenchd's own don't report the copy as the tab. It's a separate
/// process, so it works while the tab is busy.
///
/// It uses the plan like any other request, mostly read from the prompt
/// cache. Not counted in the Usage page's ledger, which upstream does for
/// its own background calls.
actor SideQuestions {
    /// The longest one gets before it's stopped.
    static let timeout: TimeInterval = 180

    private var byTab: [UUID: SideQuestion] = [:]
    private var runs: [UUID: Process] = [:]

    /// The side question showing in a tab, if any.
    func question(in tabID: UUID) -> SideQuestion? { byTab[tabID] }

    /// The `claude -p` arguments for a question about a session, as
    /// upstream's `ClaudeBackground.sideQuestion`.
    static func arguments(_ prompt: String, sessionID: String, model: String?) -> [String] {
        var arguments = [
            "-p", "--resume", sessionID, "--fork-session", "--no-session-persistence",
            "--settings", #"{"disableAllHooks":true}"#, "--permission-mode", "dontAsk", "--max-turns", "1",
            "--output-format", "stream-json", "--include-partial-messages", "--verbose",
        ]
        if let model { arguments += ["--model", model] }
        arguments.append(prompt)
        return arguments
    }

    /// Asks `question` about a tab's conversation, in place of the side
    /// question it showed before. `launch` turns `claude`'s arguments into
    /// the command to run. Returns why it can't.
    func ask(
        _ question: String, id: UUID, tabID: UUID, transcript: String?, folder: String, model: String?, running: String?,
        launch: [String]
    ) -> String? {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return "Type a question after /btw." }
        guard let transcript, FileManager.default.fileExists(atPath: transcript) else {
            return "Send Claude a message first. A side question is about the conversation so far."
        }
        guard FileManager.default.fileExists(atPath: folder) else { return "The folder this conversation ran in is gone." }
        let sessionID = URL(fileURLWithPath: transcript).deletingPathExtension().lastPathComponent

        stop(tabID)
        byTab[tabID] = SideQuestion(id: id, question: question)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch[0])
        process.arguments =
            Array(launch.dropFirst())
            + Self.arguments(SideQuestion.prompt(for: question, running: running), sessionID: sessionID, model: model)
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("BENCH_") { environment[key] = nil }
        // Set when lnxbenchd itself was started from Claude Code, which
        // would turn off saving and so leave nothing to resume.
        for key in ["CLAUDECODE", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_ENTRYPOINT"] { environment[key] = nil }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output

        // Lines in order, through one stream. A tool call kills the run here,
        // on the pipe's own thread, while its arguments are still arriving.
        let (lines, continuation) = AsyncStream.makeStream(of: String.self)
        let buffer = LineBuffer()
        output.fileHandleForReading.readabilityHandler = { [weak process] handle in
            let data = handle.availableData
            var complete = data.isEmpty ? buffer.finish() : buffer.add(data)
            if let call = complete.firstIndex(where: SideQuestionStream.startsToolCall) {
                if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
                complete = Array(complete[...call])
                handle.readabilityHandler = nil
                for line in complete { continuation.yield(line) }
                continuation.finish()
                return
            }
            for line in complete { continuation.yield(line) }
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            }
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            continuation.finish()
            byTab[tabID] = SideQuestion(id: id, question: question, state: .failed, problem: "Claude Code couldn't start.")
            return nil
        }
        runs[tabID] = process
        Task {
            for await line in lines { self.read(line, id: id, tabID: tabID) }
            await Task.detached { process.waitUntilExit() }.value
            self.ended(id: id, tabID: tabID, process: process)
        }
        Task {
            try? await Task.sleep(for: .seconds(Self.timeout))
            self.timedOut(id: id, tabID: tabID, process: process)
        }
        return nil
    }

    /// Closes a tab's side question, stopping it if it's still being
    /// answered. With an id, only if that's the one showing.
    func dismiss(tabID: UUID, id: UUID? = nil) {
        guard let current = byTab[tabID], id == nil || current.id == id else { return }
        stop(tabID)
        byTab[tabID] = nil
    }

    /// Lets go of tabs that are gone.
    func forget(except tabIDs: Set<UUID>) {
        for tabID in Set(byTab.keys).union(runs.keys) where !tabIDs.contains(tabID) {
            stop(tabID)
            byTab[tabID] = nil
        }
    }

    /// SIGKILL: a process lnxbenchd starts may have SIGTERM blocked.
    private func stop(_ tabID: UUID) {
        guard let process = runs.removeValue(forKey: tabID) else { return }
        (process.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    private func read(_ line: String, id: UUID, tabID: UUID) {
        switch SideQuestionStream.event(in: line) {
        case .text(let more):
            update(id: id, tabID: tabID) { $0.answer += more }
        case .finished(let text, let isError):
            update(id: id, tabID: tabID) {
                // A reply that stopped to use a tool still said something
                // first, which is the answer.
                if !text.isEmpty { $0.answer = text }
                if $0.answer.isEmpty {
                    $0.state = .failed
                    $0.problem = isError ? "Claude couldn't answer that here." : "Claude didn't say anything."
                } else {
                    $0.state = .answered
                }
            }
        case .toolCall:
            update(id: id, tabID: tabID) {
                guard $0.state == .asking else { return }
                if $0.answer.isEmpty {
                    $0.state = .failed
                    $0.problem =
                        "Claude tried to do something instead of answering. Side questions can only be answered from the conversation."
                } else {
                    $0.state = .answered
                }
            }
        case nil:
            break
        }
    }

    private func ended(id: UUID, tabID: UUID, process: Process) {
        if runs[tabID] === process { runs[tabID] = nil }
        let clean = process.terminationReason == .exit && process.terminationStatus == 0
        update(id: id, tabID: tabID) {
            guard $0.state == .asking else { return }
            if !$0.answer.isEmpty {
                $0.state = .answered
            } else {
                $0.state = .failed
                $0.problem = clean ? "Claude didn't say anything." : "Claude Code stopped before answering."
            }
        }
    }

    private func timedOut(id: UUID, tabID: UUID, process: Process) {
        guard process.isRunning, runs[tabID] === process else { return }
        stop(tabID)
        update(id: id, tabID: tabID) {
            // An answer that's in stays.
            guard $0.state == .asking else { return }
            $0.state = .failed
            $0.problem = "Claude took too long to answer."
        }
    }

    /// Changes the side question with this id, if it's still the one showing.
    private func update(id: UUID, tabID: UUID, _ change: (inout SideQuestion) -> Void) {
        guard var question = byTab[tabID], question.id == id else { return }
        change(&question)
        byTab[tabID] = question
    }
}

/// Splits a process's output into lines as it arrives, from the pipe's
/// own thread. Upstream's, but for copying each line before decoding it.
private final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    /// The lines this data completes.
    func add(_ data: Data) -> [String] {
        lock.withLock {
            pending.append(data)
            guard let last = pending.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
            let complete = pending[..<last]
            pending = Data(pending[pending.index(after: last)...])
            // lnxbenchd: each line copied before decoding, as String(decoding:)
            // on a Data slice can trap on Linux.
            return complete.split(separator: UInt8(ascii: "\n")).map { String(decoding: Data($0), as: UTF8.self) }
        }
    }

    /// Whatever's left, once the output has ended.
    func finish() -> [String] {
        lock.withLock {
            defer { pending = Data() }
            return pending.isEmpty ? [] : [String(decoding: pending, as: UTF8.self)]
        }
    }
}
