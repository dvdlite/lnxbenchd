import BenchCore
import Crypto
import Foundation

/// A project's tab shortcuts, as a client shows and runs them (D-018):
/// the ones in `config.toml`, and the Mac's dev server button. After
/// upstream's `TabShortcuts`, `PackageManager` and
/// `CompanionSnapshots.companionShortcuts`.
struct Shortcut: Sendable, Equatable {
    var id: String
    var name: String
    var symbol: String
    var command: String
    /// Don't start another while one runs.
    var reuses: Bool

    /// Those for a folder: a project, or a worktree under `root`.
    static func list(for path: String, root: Config.ProjectConfig, config: [Config.ShortcutConfig], devButton: Bool) -> [Shortcut] {
        var found: [Shortcut] = []
        if devButton, let dev = devCommand(in: URL(fileURLWithPath: path)) {
            found.append(Shortcut(id: "dev", name: dev, symbol: "play.fill", command: dev, reuses: true))
        }
        for shortcut in config where applies(shortcut, to: path, root: root) {
            found.append(
                Shortcut(
                    id: id(of: shortcut), name: shortcut.name, symbol: shortcut.symbol, command: shortcut.command,
                    reuses: shortcut.reuse))
        }
        return found
    }

    /// The same, said for a client: whether each runs, and its ports.
    static func companion(_ shortcuts: [Shortcut], in path: String, sessions: Sessions?) async -> [CompanionShortcut] {
        var result: [CompanionShortcut] = []
        for shortcut in shortcuts {
            let running = await sessions?.shells(running: shortcut.command, in: path) ?? []
            let ports = await sessions?.ports(ofShellsRunning: shortcut.command, in: path) ?? []
            result.append(
                CompanionShortcut(
                    id: shortcut.id, name: shortcut.name, symbol: shortcut.symbol, command: shortcut.command,
                    isRunning: !running.isEmpty, ports: ports, showsInTabBar: true))
        }
        return result
    }

    static func applies(_ shortcut: Config.ShortcutConfig, to path: String, root: Config.ProjectConfig) -> Bool {
        if let only = shortcut.project, only != root.path, only != root.name, only != URL(fileURLWithPath: root.path).lastPathComponent {
            return false
        }
        if let file = shortcut.requiredFile?.trimmingCharacters(in: .whitespaces), !file.isEmpty,
            !FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent(file).path)
        {
            return false
        }
        return true
    }

    /// The same for a shortcut whatever order the config lists it in.
    static func id(of shortcut: Config.ShortcutConfig) -> String {
        let digest = SHA256.hash(data: Data("\(shortcut.name)\n\(shortcut.command)".utf8))
        return "s-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// "pnpm run dev", when package.json has a dev script, by the lockfile
    /// that's there. After upstream's `PackageManager.devCommand`.
    static func devCommand(in folder: URL) -> String? {
        func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }
        guard has("package.json"), let data = try? Data(contentsOf: folder.appendingPathComponent("package.json")),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let scripts = json["scripts"] as? [String: Any], scripts["dev"] != nil
        else { return nil }
        let manager =
            has("bun.lock") || has("bun.lockb") ? "bun" : has("pnpm-lock.yaml") ? "pnpm" : has("yarn.lock") ? "yarn" : "npm"
        return "\(manager) run dev"
    }
}
