import BenchSyntax
import Foundation

/// `lnxbenchd doctor`: checks a host has what lnxbenchd needs, using the same
/// code paths the server does (spawning programs, tmux, the login shell).
public enum Doctor {
    public struct Check: Sendable {
        public var name: String
        public var ok: Bool
        public var detail: String
        /// Missing it only loses a feature.
        public var optional = false
    }

    public static func run(config: Config) async -> [Check] {
        var checks: [Check] = []
        func add(_ name: String, _ ok: Bool, _ detail: String, optional: Bool = false) {
            checks.append(Check(name: name, ok: ok, detail: detail, optional: optional))
        }

        add("config", true, "name \(config.name), listening on \(config.listenHost):\(config.listenPort)")
        add("public host", config.publicHost != nil, config.publicHost ?? "not set: pairing links need public_host")
        let attributes = try? FileManager.default.attributesOfItem(atPath: config.stateDirectory.path)
        let mode = (attributes?[.posixPermissions] as? Int).map { String($0, radix: 8) }
        add(
            "state folder", attributes == nil || mode == "700",
            attributes == nil ? "\(config.stateDirectory.path) (made on first use)" : "\(config.stateDirectory.path), mode \(mode ?? "?")")
        add(
            "projects", true,
            config.projects.isEmpty
                ? "none yet: add one from Workbench on the Mac, or with lnxbenchd project add <folder>"
                : "\(config.projects.count)"
        )
        for project in config.projects {
            var folder: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: project.path, isDirectory: &folder) && folder.boolValue
            add(
                "  \(project.name ?? URL(fileURLWithPath: project.path).lastPathComponent)", exists,
                exists ? project.path : "\(project.path) isn't there")
        }

        let git = await Subprocess.run(["git", "--version"])
        add("git", git.status == 0, git.status == 0 ? git.output : "not found")

        let tmux = await Subprocess.run(["tmux", "-V"])
        let version = Double(tmux.output.split(separator: " ").last?.filter { $0.isNumber || $0 == "." } ?? "") ?? 0
        add("tmux", tmux.status == 0 && version >= 3.2, tmux.status == 0 ? "\(tmux.output) (3.2 or later needed)" : "not found")
        if tmux.status == 0 {
            add("tmux session", await tmuxRoundTrip(), "a throwaway session on a private socket starts, answers and stops")
        }

        let shell = Sessions.userShell
        let claude = await Subprocess.run([shell, "-lic", "command -v claude"], environment: Tmux.agentEnvironment())
        // An interactive shell may print a banner first, its escape codes
        // running into the path: the path is what ends the output.
        let path = claude.output.firstMatch(of: /(\/[^\s\u{1B}]+)$/).map { String($0.1) } ?? ""
        add(
            "claude", claude.status == 0 && path.hasPrefix("/"),
            claude.status == 0 && path.hasPrefix("/") ? "\(path), from \(shell) -lic" : "\(shell) -lic doesn't find claude")
        if claude.status == 0, path.hasPrefix("/") {
            // Through the same shell as tabs: a token may be set only there.
            let status = await Subprocess.run(
                [shell, "-lic", "claude auth status"], environment: Tmux.agentEnvironment(), timeout: 30)
            let login = claudeLogin(fromStatus: status.output)
            add(
                "claude login", login?.loggedIn ?? true,
                login.map(describe) ?? "couldn't tell: claude auth status gave no answer (an older Claude Code?)",
                optional: login == nil)
        }

        let magick = await Subprocess.run(["magick", "-version"])
        add(
            "ImageMagick", magick.status == 0,
            magick.status == 0
                ? (magick.output.split(separator: "\n").first.map(String.init) ?? "") : "not found: pictures go whole, HEIC can't be sent",
            optional: true)
        let broken = await SyntaxColors.shared.brokenLanguages()
        add(
            "code colors", broken.isEmpty,
            broken.isEmpty
                ? "\(CodeLanguage.all.count) languages (\(CodeLanguage.all.map(\.name).joined(separator: ", ")))"
                : "these don't load: \(broken.joined(separator: ", "))")
        add("notifications", config.pushRelay != nil, config.pushRelay?.absoluteString ?? "off (push_relay)", optional: true)
        add("lock screen dashboard", true, config.dashboard.rawValue, optional: true)
        return checks
    }

    /// Whether `claude auth status` says it's logged in, and how. Its JSON
    /// may come after a login shell's banner. Nil when there's no answer.
    static func claudeLogin(fromStatus output: String) -> (loggedIn: Bool, method: String?)? {
        guard let loggedIn = output.firstMatch(of: /"loggedIn"\s*:\s*(true|false)/) else { return nil }
        let method = output.firstMatch(of: /"authMethod"\s*:\s*"([^"]*)"/).map { String($0.1) }
        return (loggedIn.1 == "true", method)
    }

    /// The login, for doctor's list. Never the account's name or address.
    static func describe(_ login: (loggedIn: Bool, method: String?)) -> String {
        guard login.loggedIn else {
            return
                "logged out: tabs open on Claude's sign-in, which Workbench can't show. Run claude auth login in a terminal on this host."
        }
        switch login.method {
        case "oauth_token": return "logged in with a token (CLAUDE_CODE_OAUTH_TOKEN)"
        case let method?: return "logged in (\(method))"
        case nil: return "logged in"
        }
    }

    /// Starts a shell in a tmux server of its own, types into it, reads the
    /// screen back, and ends the server.
    static func tmuxRoundTrip() async -> Bool {
        let tmux = Tmux(socket: "lnxbenchd-doctor-\(UUID().uuidString.prefix(8))")
        let id = UUID()
        defer {
            let folder = (ProcessInfo.processInfo.environment["TMUX_TMPDIR"] ?? "/tmp") + "/tmux-\(getuid())"
            try? FileManager.default.removeItem(atPath: folder + "/" + tmux.socket)
        }
        do {
            try await tmux.start(
                id, folder: FileManager.default.temporaryDirectory.path, environment: ["LNXBENCHD_DOCTOR": "1"],
                command: ["/bin/sh", "-c", "read line; echo \"got $line $LNXBENCHD_DOCTOR\"; sleep 30"])
        } catch {
            return false
        }
        var ok = false
        if await tmux.paste("hello", in: id), await tmux.press([.returnKey], in: id) {
            for _ in 0..<30 {
                if (await tmux.screen(id))?.contains("got hello 1") == true {
                    ok = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        await tmux.killServer()
        for _ in 0..<20 where await tmux.isServerRunning() { try? await Task.sleep(for: .milliseconds(100)) }
        let stillRunning = await tmux.isServerRunning()
        return ok && !stillRunning
    }
}
