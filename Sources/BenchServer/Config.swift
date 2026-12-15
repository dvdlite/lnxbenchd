import Foundation
import TOMLDecoder

/// `config.toml`: what lnxbenchd serves and where.
public struct Config: Sendable, Equatable {
    /// What the app shows as this host's name, like "buildbox". Defaults to
    /// the machine's host name.
    public var name: String
    /// The name clients reach lnxbenchd at, with a valid TLS certificate, as
    /// it goes in pairing links: `bench://pair?host=<publicHost>&token=…`.
    public var publicHost: String?
    /// Where to listen. lnxbenchd speaks plain `ws://`; something in front of
    /// it (Caddy, nginx, Tailscale Serve) terminates TLS.
    public var listenHost: String
    public var listenPort: Int
    /// Peers whose `X-Forwarded-For` header is believed, for throttling and
    /// logging by the real client address. Usually the reverse proxy.
    public var trustedProxies: [String]
    /// Devices and other state. Defaults to `$XDG_STATE_HOME/lnxbenchd`.
    public var stateDirectory: URL
    public var projects: [ProjectConfig]
    /// What starts Claude Code in a new tab, run by a login shell. lnxbenchd
    /// adds its own flags after it, so a wrapper has to pass them on.
    public var claudeCommand: String
    /// lnxbenchd's tmux server: `tmux -L <tmuxSocket>`. Never the default one.
    public var tmuxSocket: String
    /// Where Claude Code keeps its settings and conversations, for past
    /// sessions: `$CLAUDE_CONFIG_DIR`, or `~/.claude`.
    public var claudeConfigDirectory: URL
    /// Where phone notifications go: Workbench's push relay, which holds
    /// the iPhone app's APNs key. Nil turns them off.
    public var pushRelay: URL?
    /// How much the phone's lock screen dashboard shows.
    public var dashboard: DashboardLevel
    /// Say yes for you when Claude Code asks whether to trust a project's
    /// folder in a new tab (D-016). Off: the app shows the question.
    public var trustProjectFolders: Bool
    /// Tab shortcuts the apps can run and stop, like a dev server (D-018).
    public var shortcuts: [ShortcutConfig]
    /// The Mac's dev server button: "npm run dev" and the like, in
    /// JavaScript projects whose package.json has a dev script.
    public var devButton: Bool

    /// A command a client can start in its own tab, and stop.
    public struct ShortcutConfig: Sendable, Equatable {
        public var name: String
        public var command: String
        /// An SF Symbol for the button.
        public var symbol: String
        /// Only in this project, by path or name (and its worktrees). Nil: every project.
        public var project: String?
        /// Only in projects that have this file or folder, like "package.json".
        public var requiredFile: String?
        /// Don't start another while one is still running, which suits dev servers.
        public var reuse: Bool

        public init(
            name: String, command: String, symbol: String = "terminal", project: String? = nil,
            requiredFile: String? = nil, reuse: Bool = false
        ) {
            self.name = name
            self.command = command
            self.symbol = symbol
            self.project = project
            self.requiredFile = requiredFile
            self.reuse = reuse
        }
    }

    public struct ProjectConfig: Sendable, Equatable {
        /// Absolute, with `~` expanded.
        public var path: String
        /// Shown in the sidebar; defaults to the folder's name.
        public var name: String?
    }

    public static let defaultPort = 48800
    public static let defaultTmuxSocket = "lnxbenchd"

    public static var defaultClaudeConfigDirectory: URL {
        let path = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? Paths.home + "/.claude"
        return URL(fileURLWithPath: Paths.expand(path), isDirectory: true)
    }

    public init(
        name: String, publicHost: String? = nil, listenHost: String = "127.0.0.1", listenPort: Int = Config.defaultPort,
        trustedProxies: [String] = [], stateDirectory: URL, projects: [ProjectConfig] = [],
        claudeCommand: String = "claude", tmuxSocket: String = Config.defaultTmuxSocket,
        claudeConfigDirectory: URL = Config.defaultClaudeConfigDirectory, pushRelay: URL? = nil,
        dashboard: DashboardLevel = .counts, trustProjectFolders: Bool = false, shortcuts: [ShortcutConfig] = [],
        devButton: Bool = true
    ) {
        self.name = name
        self.publicHost = publicHost
        self.listenHost = listenHost
        self.listenPort = listenPort
        self.trustedProxies = trustedProxies
        self.stateDirectory = stateDirectory
        self.projects = projects
        self.claudeCommand = claudeCommand
        self.tmuxSocket = tmuxSocket
        self.claudeConfigDirectory = claudeConfigDirectory
        self.pushRelay = pushRelay
        self.dashboard = dashboard
        self.trustProjectFolders = trustProjectFolders
        self.shortcuts = shortcuts
        self.devButton = devButton
    }
}

public enum ConfigError: Error, CustomStringConvertible {
    case unreadable(path: String, reason: String)
    case invalid(String)

    public var description: String {
        switch self {
        case .unreadable(let path, let reason): "Can't read \(path): \(reason)"
        case .invalid(let reason): "Invalid config: \(reason)"
        }
    }
}

extension Config {
    /// `$XDG_CONFIG_HOME/lnxbenchd/config.toml`, or `~/.config/lnxbenchd/config.toml`.
    public static var defaultPath: String {
        let base =
            ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? Paths.home + "/.config"
        return base + "/lnxbenchd/config.toml"
    }

    /// `$XDG_STATE_HOME/lnxbenchd`, or `~/.local/state/lnxbenchd`.
    public static var defaultStateDirectory: URL {
        let base =
            ProcessInfo.processInfo.environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? Paths.home + "/.local/state"
        return URL(fileURLWithPath: base + "/lnxbenchd", isDirectory: true)
    }

    public static func load(path: String) throws -> Config {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw ConfigError.unreadable(path: path, reason: (error as NSError).localizedDescription)
        }
        return try parse(data)
    }

    public static func parse(_ data: Data) throws -> Config {
        let file: File
        do {
            file = try TOMLDecoder().decode(File.self, from: data)
        } catch {
            throw ConfigError.invalid("\(error)")
        }
        let listen = try parseListen(file.listen ?? "127.0.0.1:\(defaultPort)")
        let projects = try (file.project ?? []).map { project -> ProjectConfig in
            let path = Paths.expand(project.path)
            guard path.hasPrefix("/") else { throw ConfigError.invalid("project path must be absolute: \(project.path)") }
            return ProjectConfig(path: path, name: project.name)
        }
        if let host = file.public_host, host.isEmpty || host.contains("/") || host.contains("://") {
            throw ConfigError.invalid("public_host is a host name (optionally with :port), not a URL: \(host)")
        }
        let socket = file.tmux_socket ?? defaultTmuxSocket
        guard !socket.isEmpty, socket != "default", socket.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            throw ConfigError.invalid("tmux_socket is a name of letters, digits, - and _, and not \"default\": \(socket)")
        }
        let claude = (file.claude_command ?? "claude").components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !claude.isEmpty else { throw ConfigError.invalid("claude_command is empty") }
        var relay: URL? = PushRelay.workbench
        if let text = file.push_relay?.trimmingCharacters(in: .whitespaces) {
            if text.isEmpty || text == "off" {
                relay = nil
            } else {
                guard let url = URL(string: text), url.scheme == "https" || url.scheme == "http", url.host != nil else {
                    throw ConfigError.invalid("push_relay is a URL, or \"off\": \(text)")
                }
                relay = url
            }
        }
        let dashboard =
            try file.dashboard.map { text -> DashboardLevel in
                guard let level = DashboardLevel(rawValue: text) else {
                    throw ConfigError.invalid("dashboard is off, counts or full: \(text)")
                }
                return level
            } ?? .counts
        return Config(
            name: file.name ?? Paths.hostName,
            publicHost: file.public_host,
            listenHost: listen.host,
            listenPort: listen.port,
            trustedProxies: file.trusted_proxies ?? [],
            stateDirectory: file.state_dir.map { URL(fileURLWithPath: Paths.expand($0), isDirectory: true) } ?? defaultStateDirectory,
            projects: projects,
            claudeCommand: claude,
            tmuxSocket: socket,
            claudeConfigDirectory: file.claude_config_dir.map { URL(fileURLWithPath: Paths.expand($0), isDirectory: true) }
                ?? defaultClaudeConfigDirectory,
            pushRelay: relay,
            dashboard: dashboard,
            trustProjectFolders: file.trust_project_folders ?? false,
            shortcuts: try (file.shortcut ?? []).map { shortcut in
                let name = shortcut.name.trimmingCharacters(in: .whitespaces)
                let command = shortcut.command.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !command.isEmpty else { throw ConfigError.invalid("a shortcut needs a name and a command") }
                return ShortcutConfig(
                    name: name, command: command, symbol: shortcut.symbol ?? "terminal", project: shortcut.project.map(Paths.expand),
                    requiredFile: shortcut.required_file, reuse: shortcut.reuse ?? false)
            },
            devButton: file.dev_button ?? true
        )
    }

    /// "host:port", "[v6]:port" or ":port" (all addresses).
    static func parseListen(_ text: String) throws -> (host: String, port: Int) {
        guard let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]), (1...65535).contains(port) else {
            throw ConfigError.invalid("listen must be host:port, like 127.0.0.1:\(defaultPort): \(text)")
        }
        var host = String(text[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return (host.isEmpty ? "0.0.0.0" : host, port)
    }

    /// The file as written: TOML keys in snake_case.
    private struct File: Decodable {
        var name: String?
        var public_host: String?
        var listen: String?
        var trusted_proxies: [String]?
        var state_dir: String?
        var claude_command: String?
        var tmux_socket: String?
        var claude_config_dir: String?
        var push_relay: String?
        var dashboard: String?
        var trust_project_folders: Bool?
        var dev_button: Bool?
        var project: [Project]?
        var shortcut: [Shortcut]?

        struct Shortcut: Decodable {
            var name: String
            var command: String
            var symbol: String?
            var project: String?
            var required_file: String?
            var reuse: Bool?
        }

        struct Project: Decodable {
            var path: String
            var name: String?
        }
    }
}

enum Paths {
    static var home: String {
        ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
    }

    static func expand(_ path: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + path.dropFirst() }
        return path
    }

    /// `~/x` for a path in the home folder.
    static func abbreviatingHome(_ path: String) -> String {
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static var hostName: String {
        let name = ProcessInfo.processInfo.hostName
        return String(name.split(separator: ".").first ?? Substring(name))
    }
}
