import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// Tab shortcuts from the config, and the dev server button.
@Suite(.serialized) struct ShortcutTests {
    @Test func shortcutsAreRead() throws {
        let config = try Config.parse(
            Data(
                """
                dev_button = false

                [[shortcut]]
                name = "Watch"
                command = "make watch"
                project = "~/src/app"
                required_file = "Makefile"
                reuse = true

                [[shortcut]]
                name = "Logs"
                command = "journalctl --user -f"
                symbol = "doc.text.magnifyingglass"
                """.utf8))
        #expect(!config.devButton)
        #expect(config.shortcuts.count == 2)
        #expect(config.shortcuts[0].project == Paths.home + "/src/app")
        #expect(config.shortcuts[0].reuse)
        #expect(config.shortcuts[1].symbol == "doc.text.magnifyingglass")
        #expect(throws: ConfigError.self) { try Config.parse(Data("[[shortcut]]\nname = \"x\"\ncommand = \" \"".utf8)) }
    }

    @Test func whichApplyWhere() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-shortcuts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("app"), other = root.appendingPathComponent("other")
        for folder in [app, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try #"{"scripts":{"dev":"vite"}}"#.write(to: app.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "".write(to: app.appendingPathComponent("pnpm-lock.yaml"), atomically: true, encoding: .utf8)
        let config = [
            Config.ShortcutConfig(name: "Everywhere", command: "true"),
            Config.ShortcutConfig(name: "App only", command: "true", project: app.path),
            Config.ShortcutConfig(name: "Needs Makefile", command: "make", requiredFile: "Makefile"),
        ]
        let inApp = Shortcut.list(for: app.path, root: .init(path: app.path, name: nil), config: config, devButton: true)
        #expect(inApp.map(\.name) == ["pnpm run dev", "Everywhere", "App only"])
        #expect(inApp.first?.id == "dev" && inApp.first?.reuses == true)
        let inOther = Shortcut.list(for: other.path, root: .init(path: other.path, name: nil), config: config, devButton: true)
        #expect(inOther.map(\.name) == ["Everywhere"])
        // Ids stay put whatever the order.
        #expect(Shortcut.id(of: config[0]) == Shortcut.id(of: Config.ShortcutConfig(name: "Everywhere", command: "true")))
        #expect(Shortcut.id(of: config[0]) != Shortcut.id(of: config[1]))
    }

    @Test func aShortcutRunsInItsOwnTabAndItsServerIsFound() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-shortcut-run-\(UUID().uuidString)")
        let project = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let sessions = Sessions(
            stateDirectory: root.appendingPathComponent("state"), tmuxSocket: "lnxbenchd-test-\(UUID().uuidString.prefix(8))",
            claudeCommand: "true")
        defer { try? FileManager.default.removeItem(at: root) }
        let command = "python3 -m http.server 0 --bind 127.0.0.1"
        do {
            try await sessions.runShell(command, in: project.path)
            var ports: [Int] = []
            for _ in 0..<60 where ports.isEmpty {
                try await Task.sleep(for: .milliseconds(250))
                await sessions.refresh(force: true)
                await sessions.rescanPortsForTests()
                ports = await sessions.ports(ofShellsRunning: command, in: project.path)
            }
            #expect(await sessions.shells(running: command, in: project.path).count == 1)
            let port = try #require(ports.first)
            #expect(await sessions.servers(projectPath: project.path).map(\.port) == [port])
            #expect(await sessions.isServing(port))
            // Not Claude tabs.
            #expect(await sessions.companionSessions(projectPath: project.path).isEmpty)
            await sessions.stopShells(running: command, in: project.path)
            #expect(await sessions.shells(running: command, in: project.path).isEmpty)
        } catch {
            await sessions.tmux.killServer()
            throw error
        }
        await sessions.tmux.killServer()
        // tmux can leave its socket file behind.
        let folder = (ProcessInfo.processInfo.environment["TMUX_TMPDIR"] ?? "/tmp") + "/tmux-\(getuid())"
        try? FileManager.default.removeItem(atPath: folder + "/" + sessions.tmux.socket)
    }
}
