import Foundation
#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// A key, as the drivers name them (upstream's `TerminalSurfaceView.SpecialKey`).
enum TerminalKey: Equatable, Sendable {
    case returnKey, escape
    case rightArrow, downArrow, upArrow, backspace
    /// Ctrl+Return: Claude Code's "send now" for queued messages.
    case controlReturn
    /// 1 through 9 on the top row: picks an option in Claude Code's pickers.
    case digit(Int)
    /// Shift+Tab: steps Claude Code to its next permission mode.
    case backTab
    /// N: opens the notes on the picked option.
    case notes

    /// The key as `tmux send-keys` names it.
    var tmuxName: String {
        switch self {
        case .returnKey: "Enter"
        case .escape: "Escape"
        case .rightArrow: "Right"
        case .downArrow: "Down"
        case .upArrow: "Up"
        case .backspace: "BSpace"
        case .controlReturn: "C-Enter"
        case .digit(let n): String(max(1, min(9, n)))
        case .backTab: "BTab"
        case .notes: "n"
        }
    }
}

/// lnxbenchd's own tmux server (`tmux -L <socket>`), one tmux session per
/// agent tab. Never the default server: people keep their own sessions
/// there.
struct Tmux: Sendable {
    let socket: String

    /// A tmux session's name for a tab.
    static func name(_ tabID: UUID) -> String { "bench-\(tabID.uuidString)" }

    struct Pane: Sendable, Equatable {
        var title: String
        var pid: Int32?
    }

    /// Starts `command` in a new detached session. `environment` goes to
    /// the session's first process only.
    func start(
        _ tabID: UUID, folder: String, environment: [String: String], command: [String],
        width: Int = 200, height: Int = 50
    ) async throws {
        var arguments = ["new-session", "-d", "-s", Self.name(tabID), "-c", folder, "-x", "\(width)", "-y", "\(height)"]
        for (key, value) in environment.sorted(by: { $0.key < $1.key }) { arguments += ["-e", "\(key)=\(value)"] }
        arguments += command
        let startsServer = !(await isServerRunning())
        let result = await run(arguments, startsServer: startsServer)
        guard result.status == 0 else { throw TmuxError.failed(result.error) }
        // Keys like Ctrl+Return (Claude Code's "send queued messages now")
        // reach a program that asks for them only with this on.
        if startsServer { _ = await run(["set-option", "-s", "extended-keys", "on"]) }
    }

    /// Every lnxbenchd tab tmux has, with its pane's title.
    func panes() async -> [UUID: Pane]? {
        let result = await run(["list-panes", "-a", "-F", "#{session_name}\t#{pane_pid}\t#{pane_title}"])
        guard result.status == 0 else {
            // No server is no sessions; anything else is a failure.
            return result.error.contains("no server running") || result.error.contains("error connecting") ? [:] : nil
        }
        var panes: [UUID: Pane] = [:]
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0].hasPrefix("bench-"), let id = UUID(uuidString: String(parts[0].dropFirst(6))),
                panes[id] == nil
            else { continue }
            panes[id] = Pane(title: String(parts[2]), pid: Int32(parts[1]))
        }
        return panes
    }

    // MARK: Shortcut tabs

    /// A shortcut's tmux session: `shell-<id>`, apart from Claude's tabs.
    static func shellName(_ id: UUID) -> String { "shell-\(id.uuidString)" }

    /// A shortcut tab as tmux has it: its process, folder and command.
    struct Shell: Sendable, Equatable {
        var pid: Int32?
        var folder: String
        var command: String
    }

    /// Starts a shortcut's command in a session of its own. The command is
    /// kept as a user option, so it's known again after lnxbenchd restarts.
    func startShell(_ id: UUID, folder: String, environment: [String: String], command: [String], shortcut: String) async throws {
        var arguments = ["new-session", "-d", "-s", Self.shellName(id), "-c", folder, "-x", "200", "-y", "50"]
        for (key, value) in environment.sorted(by: { $0.key < $1.key }) { arguments += ["-e", "\(key)=\(value)"] }
        arguments += command
        let startsServer = !(await isServerRunning())
        let result = await run(arguments, startsServer: startsServer)
        guard result.status == 0 else { throw TmuxError.failed(result.error) }
        if startsServer { _ = await run(["set-option", "-s", "extended-keys", "on"]) }
        _ = await run(["set-option", "-t", Self.shellName(id), "@bench_shortcut", shortcut])
    }

    /// Every shortcut tab tmux has.
    func shells() async -> [UUID: Shell] {
        let result = await run(["list-panes", "-a", "-F", "#{session_name}\t#{pane_pid}\t#{session_path}\t#{@bench_shortcut}"])
        guard result.status == 0 else { return [:] }
        var shells: [UUID: Shell] = [:]
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0].hasPrefix("shell-"), let id = UUID(uuidString: String(parts[0].dropFirst(6))),
                shells[id] == nil
            else { continue }
            shells[id] = Shell(pid: Int32(parts[1]), folder: String(parts[2]), command: String(parts[3]))
        }
        return shells
    }

    func killShell(_ id: UUID) async {
        _ = await run(["kill-session", "-t", Self.shellName(id)])
    }

    /// The visible screen, as text.
    func screen(_ tabID: UUID) async -> String? {
        let result = await run(["capture-pane", "-p", "-t", Self.name(tabID) + ":"])
        return result.status == 0 ? result.output : nil
    }

    func press(_ keys: [TerminalKey], in tabID: UUID) async -> Bool {
        await run(["send-keys", "-t", Self.name(tabID) + ":"] + keys.map(\.tmuxName)).status == 0
    }

    /// Text as a paste, bracketed when the program asked for that, so a
    /// line break doesn't send it early.
    func paste(_ text: String, in tabID: UUID) async -> Bool {
        let buffer = "lnxbenchd-\(UUID().uuidString)"
        guard await run(["load-buffer", "-b", buffer, "-"], input: Data(text.utf8)).status == 0 else { return false }
        return await run(["paste-buffer", "-p", "-d", "-b", buffer, "-t", Self.name(tabID) + ":"]).status == 0
    }

    func kill(_ tabID: UUID) async {
        _ = await run(["kill-session", "-t", Self.name(tabID)])
    }

    func isServerRunning() async -> Bool {
        await run(["list-sessions"]).status == 0
    }

    /// Ends the whole server. For tests.
    func killServer() async {
        _ = await run(["kill-server"])
    }

    private func run(_ arguments: [String], input: Data? = nil, startsServer: Bool = false) async -> Subprocess.Result {
        var command = ["tmux", "-L", socket] + arguments
        // Under systemd the server would be in lnxbenchd's own cgroup, and a
        // restart of lnxbenchd would take every agent with it. Its own scope
        // lets it outlive lnxbenchd, as tmux sessions should.
        if startsServer, ProcessInfo.processInfo.environment["INVOCATION_ID"] != nil {
            command = ["systemd-run", "--user", "--scope", "--quiet", "--collect", "--unit", "lnxbenchd-tmux-\(socket)"] + command
        }
        // The server's environment is every agent's, before the login
        // shell adds the user's own settings.
        return await Subprocess.run(command, input: input, environment: startsServer ? Self.agentEnvironment() : nil)
    }

    /// lnxbenchd's environment without what Claude Code sets for programs
    /// it runs. When lnxbenchd itself runs under Claude Code (in tests, say),
    /// those make an agent think it's that session's child, and it can't
    /// sign in.
    static func agentEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        environment.filter { key, _ in
            // A sign-in token is the user's, not the session's: it stays.
            key == "CLAUDE_CODE_OAUTH_TOKEN"
                || !(key == "CLAUDECODE" || key.hasPrefix("CLAUDE_CODE_") || key == "CLAUDE_PID" || key == "CLAUDE_EFFORT")
        }
    }
}

enum TmuxError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self {
        case .failed(let message): "tmux: " + (message.isEmpty ? "failed" : message)
        }
    }
}

/// Runs a program found on PATH and collects what it prints.
///
/// Not Foundation's `Process`: on Linux it learns that a child exited when
/// a socket the child inherits closes, and a child that leaves a daemon
/// behind (tmux starting its server) never closes it, so it waits
/// forever. Here the child gets only stdin, stdout and stderr, and exit
/// is `waitpid`.
enum Subprocess {
    struct Result: Sendable {
        var status: Int32
        /// Stdout as text, trimmed of line breaks at either end.
        var output: String
        var error: String
        /// Stdout as it came.
        var data = Data()
    }

    /// `environment` replaces lnxbenchd's own, when given. `timeout` kills
    /// the program after that many seconds, for ones that reach the network.
    static func run(
        _ command: [String], input: Data? = nil, folder: String? = nil,
        environment: [String: String]? = nil, timeout: TimeInterval? = nil
    ) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(
                    returning: runBlocking(command, input: input, folder: folder, environment: environment, timeout: timeout))
            }
        }
    }

    /// A program that exits without reading its input would otherwise
    /// kill lnxbenchd with SIGPIPE when the input is written. Children get
    /// the default back (POSIX_SPAWN_SETSIGDEF below).
    private static let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN) }()

    private static func runBlocking(
        _ command: [String], input: Data?, folder: String?, environment: [String: String]?, timeout: TimeInterval? = nil
    ) -> Result {
        _ = ignoreBrokenPipes
        func failed(_ what: String) -> Result { Result(status: -1, output: "", error: "\(what): \(String(cString: strerror(errno)))") }
        var stdinPipe: [Int32] = [-1, -1], outPipe: [Int32] = [-1, -1], errPipe: [Int32] = [-1, -1]
        // Children spawned here get nothing past stderr (closefrom), and
        // close-on-exec covers anything else that might exec.
        func makePipe(_ fds: inout [Int32]) -> Bool {
            guard pipe(&fds) == 0 else { return false }
            for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            return true
        }
        guard makePipe(&stdinPipe) else { return failed("pipe") }
        guard makePipe(&outPipe) else { close(stdinPipe[0]); close(stdinPipe[1]); return failed("pipe") }
        guard makePipe(&errPipe) else {
            for fd in stdinPipe + outPipe { close(fd) }
            return failed("pipe")
        }
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if input != nil {
            posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        #if canImport(Glibc)
            posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        #else
            // musl has no closefrom: close each descriptor open now.
            for name in (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? [] {
                if let fd = Int32(name), fd > 2 { posix_spawn_file_actions_addclose(&actions, fd) }
            }
        #endif
        if let folder { posix_spawn_file_actions_addchdir_np(&actions, folder) }

        // A clean slate for signals: nothing blocked, nothing ignored. The
        // server's (SIGPIPE ignored, others blocked for its own handling)
        // would otherwise pass to tmux and every agent, and a pane that
        // ignores SIGHUP outlives its session.
        var attributes = posix_spawnattr_t()
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))

        let arguments = ["/usr/bin/env"] + command
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        var pid: pid_t = 0
        // Always passed explicitly: `environ` is a plain global in C.
        var envp: [UnsafeMutablePointer<CChar>?] =
            (environment ?? ProcessInfo.processInfo.environment)
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in envp { free(pointer) } }
        let spawned = posix_spawn(&pid, "/usr/bin/env", &actions, &attributes, &argv, &envp)
        for fd in [stdinPipe[0], outPipe[1], errPipe[1]] { close(fd) }
        guard spawned == 0 else {
            for fd in [stdinPipe[1], outPipe[0], errPipe[0]] { close(fd) }
            errno = spawned
            return failed("spawn")
        }
        // Read both while feeding the input, so no pipe fills up and stalls it.
        let group = DispatchGroup()
        let collected = Collected()
        for (fd, isError) in [(outPipe[0], false), (errPipe[0], true)] {
            group.enter()
            DispatchQueue.global().async {
                let data = FileHandle(fileDescriptor: fd, closeOnDealloc: true).readDataToEndOfFile()
                if isError { collected.add(err: data) } else { collected.add(out: data) }
                group.leave()
            }
        }
        // Until it's reaped below, the pid is still this child's.
        let stop = DispatchWorkItem { kill(pid, SIGKILL) }
        if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop) }
        let writer = FileHandle(fileDescriptor: stdinPipe[1], closeOnDealloc: true)
        if let input { try? writer.write(contentsOf: input) }
        try? writer.close()
        var status: Int32 = 0
        // Waited for without reaping, so the kill can't reach a reused pid.
        var exited = siginfo_t()
        while waitid(P_PID, id_t(pid), &exited, WEXITED | WNOWAIT) == -1, errno == EINTR {}
        stop.cancel()
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        group.wait()
        let (out, err) = collected.text
        // Exited: its code; killed by a signal: 128 + the signal, as shells say.
        let code = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return Result(status: code, output: out, error: err, data: collected.raw)
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data(), err = Data()
        func add(out data: Data) { lock.withLock { self.out.append(data) } }
        func add(err data: Data) { lock.withLock { self.err.append(data) } }
        var raw: Data { lock.withLock { out } }
        var text: (String, String) {
            lock.withLock {
                (
                    String(decoding: out, as: UTF8.self).trimmingCharacters(in: .newlines),
                    String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }
    }
}
