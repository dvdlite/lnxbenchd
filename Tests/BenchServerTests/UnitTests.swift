import BenchCore
import Foundation
import Testing
@testable import BenchServer

struct ConfigTests {
    @Test func parsesAFullConfig() throws {
        let config = try Config.parse(
            Data(
                """
                name = "lab"
                public_host = "bench.example.com"
                listen = "10.0.0.5:48800"
                trusted_proxies = ["10.0.0.1"]
                state_dir = "/var/tmp/lnxbenchd-test"

                [[project]]
                path = "/srv/app"
                name = "App"

                [[project]]
                path = "/srv/other"
                """.utf8))
        #expect(config.name == "lab")
        #expect(config.publicHost == "bench.example.com")
        #expect(config.listenHost == "10.0.0.5")
        #expect(config.listenPort == 48800)
        #expect(config.trustedProxies == ["10.0.0.1"])
        #expect(config.stateDirectory.path == "/var/tmp/lnxbenchd-test")
        #expect(config.projects == [.init(path: "/srv/app", name: "App"), .init(path: "/srv/other", name: nil)])
        #expect(!config.trustProjectFolders)
        #expect(try Config.parse(Data("trust_project_folders = true".utf8)).trustProjectFolders)
    }

    @Test func defaultsToLocalhostOnly() throws {
        let config = try Config.parse(Data("".utf8))
        #expect(config.listenHost == "127.0.0.1")
        #expect(config.listenPort == Config.defaultPort)
        #expect(config.projects.isEmpty)
        #expect(!config.name.isEmpty)
    }

    @Test func expandsTilde() throws {
        let config = try Config.parse(Data("[[project]]\npath = \"~/code\"\n".utf8))
        #expect(config.projects[0].path == Paths.home + "/code")
    }

    @Test func rejectsRelativePathsAndURLs() {
        #expect(throws: ConfigError.self) { try Config.parse(Data("[[project]]\npath = \"code\"\n".utf8)) }
        #expect(throws: ConfigError.self) { try Config.parse(Data("public_host = \"https://x.example\"\n".utf8)) }
        #expect(throws: ConfigError.self) { try Config.parse(Data("listen = \"nope\"\n".utf8)) }
        #expect(throws: ConfigError.self) { try Config.parse(Data("listen = \"1.2.3.4:99999\"\n".utf8)) }
    }

    @Test func agentSettings() throws {
        let defaults = try Config.parse(Data("".utf8))
        #expect(defaults.claudeCommand == "claude")
        #expect(defaults.tmuxSocket == "lnxbenchd")
        let set = try Config.parse(Data("claude_command = \"/opt/claude --model x\"\ntmux_socket = \"bench-2\"\n".utf8))
        #expect(set.claudeCommand == "/opt/claude --model x")
        #expect(set.tmuxSocket == "bench-2")
        // Never the default tmux server, and nothing that's a path.
        #expect(throws: ConfigError.self) { try Config.parse(Data("tmux_socket = \"default\"\n".utf8)) }
        #expect(throws: ConfigError.self) { try Config.parse(Data("tmux_socket = \"../x\"\n".utf8)) }
        #expect(throws: ConfigError.self) { try Config.parse(Data("claude_command = \" \"\n".utf8)) }
    }

    @Test func listenForms() throws {
        #expect(try Config.parseListen(":48800") == ("0.0.0.0", 48800))
        #expect(try Config.parseListen("[::1]:9") == ("::1", 9))
    }
}

struct DeviceStoreTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-test-\(UUID().uuidString)/state")

    @Test func pairsChecksAndRevokes() throws {
        let store = DeviceStore(stateDirectory: directory)
        let mac = try store.pair(device: "mac")
        let phone = try store.pair(device: "phone")
        #expect(mac != phone)
        #expect(store.device(for: mac) == "mac")
        #expect(store.device(for: phone) == "phone")
        #expect(store.device(for: mac + "x") == nil)
        #expect(store.device(for: "") == nil)
        try store.revoke(device: "mac")
        #expect(store.device(for: mac) == nil)
        #expect(store.device(for: phone) == "phone")
        #expect(throws: DeviceError.self) { try store.revoke(device: "mac") }
    }

    @Test func keepsOnlyHashesWithTightPermissions() throws {
        let store = DeviceStore(stateDirectory: directory)
        let token = try store.pair(device: "mac")
        let text = try String(contentsOf: store.file, encoding: .utf8)
        #expect(!text.contains(token))
        #expect(text.contains(DeviceStore.hash(token)))
        let fileMode = try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? Int
        let directoryMode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600)
        #expect(directoryMode == 0o700)
    }

    @Test func aNameIsPairedOnceUnlessReplaced() throws {
        let store = DeviceStore(stateDirectory: directory)
        let first = try store.pair(device: "mac")
        #expect(throws: DeviceError.self) { try store.pair(device: "mac") }
        let second = try store.pair(device: "mac", replacing: true)
        #expect(store.device(for: first) == nil)
        #expect(store.device(for: second) == "mac")
        #expect(try store.list().count == 1)
    }

    @Test func anUnreadableFileRevokesNobody() throws {
        let store = DeviceStore(stateDirectory: directory)
        _ = try store.pair(device: "mac")
        try Data("not json".utf8).write(to: store.file)
        #expect(store.isPaired("mac"))
        try FileManager.default.removeItem(at: store.file)
        #expect(!store.isPaired("mac"))
    }

    @Test func rejectsOddNames() {
        let store = DeviceStore(stateDirectory: directory)
        #expect(throws: DeviceError.self) { try store.pair(device: "") }
        #expect(throws: DeviceError.self) { try store.pair(device: "a/b") }
        #expect(throws: DeviceError.self) { try store.pair(device: "line\nbreak") }
    }

    @Test func constantTimeEquality() {
        #expect(DeviceStore.constantTimeEqual([1, 2, 3], [1, 2, 3]))
        #expect(!DeviceStore.constantTimeEqual([1, 2, 3], [1, 2, 4]))
        #expect(!DeviceStore.constantTimeEqual([1, 2], [1, 2, 3]))
        #expect(DeviceStore.bytes(hex: "00ff10") == [0, 255, 16])
        #expect(DeviceStore.bytes(hex: "0g") == nil)
    }
}

struct TmuxTests {
    @Test func agentsDontInheritClaudeCodesOwnVariables() {
        let kept = Tmux.agentEnvironment([
            "PATH": "/bin", "CLAUDECODE": "1", "CLAUDE_CODE_ENTRYPOINT": "cli",
            "CLAUDE_CODE_CHILD_SESSION": "x", "CLAUDE_PID": "9", "CLAUDE_CONFIG_DIR": "/c",
            "ANTHROPIC_MODEL": "m", "CLAUDE_CODE_OAUTH_TOKEN": "t",
        ])
        #expect(kept == ["PATH": "/bin", "CLAUDE_CONFIG_DIR": "/c", "ANTHROPIC_MODEL": "m", "CLAUDE_CODE_OAUTH_TOKEN": "t"])
    }

    @Test func subprocessesGetTheirOwnSignalsAndEnvironment() async {
        // A clean signal mask: the shell can see SIGINT isn't blocked.
        let blocked = await Subprocess.run(["sh", "-c", "grep SigBlk /proc/self/status"])
        #expect(blocked.output.hasSuffix("0000000000000000"))
        let env = await Subprocess.run(["sh", "-c", "echo \"$ONLY\""], environment: ["ONLY": "this", "PATH": "/usr/bin:/bin"])
        #expect(env.output == "this")
        let piped = await Subprocess.run(["cat"], input: Data("in\n".utf8))
        #expect(piped.status == 0 && piped.output == "in")
        #expect(await Subprocess.run(["sh", "-c", "exit 3"]).status == 3)
    }
}

struct FileDescriptorTests {
    static func openCount() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count) ?? 0 }

    /// A long-running server runs git and tmux every second: nothing it
    /// runs may cost a file descriptor.
    @Test func runningProgramsLeaksNoDescriptors() async {
        _ = await Subprocess.run(["true"])
        let before = Self.openCount()
        for _ in 0..<300 { _ = await Git.run(["--version"]) }
        for _ in 0..<50 { _ = await Subprocess.run(["cat"], input: Data("x".utf8)) }
        // Other tests run alongside and open files too, so a margin; a
        // leak (Foundation's Process: about one per run) is hundreds.
        #expect(Self.openCount() < before + 100)
    }
}

struct PictureTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-pics-\(UUID().uuidString)/attached-images")

    static func image(_ format: String) async -> Data? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-\(UUID().uuidString).\(format)")
        defer { try? FileManager.default.removeItem(at: file) }
        guard await Subprocess.run(["magick", "-size", "4x4", "xc:red", file.path]).status == 0 else { return nil }
        return try? Data(contentsOf: file)
    }

    @Test func formatsAreToldByTheirFirstBytes() {
        #expect(Pictures.format(of: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0])) == .png)
        #expect(Pictures.format(of: Data([0xFF, 0xD8, 0xFF, 0xE0])) == .jpg)
        #expect(Pictures.format(of: Data("GIF89a....".utf8)) == .gif)
        #expect(Pictures.format(of: Data("RIFF\0\0\0\0WEBPVP8 ".utf8)) == .webp)
        #expect(Pictures.format(of: Data("RIFF\0\0\0\0WAVEfmt ".utf8)) == nil)
        #expect(Pictures.format(of: Data("hello".utf8)) == nil)
        #expect(Pictures.format(of: Data()) == nil)
    }

    @Test func savedPrivatelyAndConvertedWhenNeeded() async throws {
        let pictures = Pictures(folder: folder)
        let png = try #require(await Self.image("png"))
        let tiff = try #require(await Self.image("tiff"))
        let files = await pictures.save([png, Data("not a picture".utf8), tiff])
        #expect(files.map(\.pathExtension) == ["png", "png"])
        #expect(try Data(contentsOf: files[0]) == png)
        #expect(Pictures.format(of: try Data(contentsOf: files[1])) == .png)
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
        // Nothing left over from the conversion.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }
}

struct ProjectTests {
    @Test func idsAreStableAndDistinct() {
        let a = Projects.id(for: "/srv/app")
        #expect(a == Projects.id(for: "/srv/app"))
        #expect(a != Projects.id(for: "/srv/app2"))
        #expect(a.uuidString.dropFirst(14).first == "8")  // version 8
    }

    @Test func readsTheBranchOfAGitFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = await Git.run(["-C", folder.path, "init", "-q", "-b", "trunk"])
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-plain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: plain) }

        let snapshot = await Projects([.init(path: folder.path, name: nil), .init(path: plain.path, name: "Plain")]).snapshot()
        #expect(snapshot.projects.count == 2)
        #expect(snapshot.projects[0].name == folder.lastPathComponent)
        #expect(snapshot.projects[0].branch == "trunk")
        #expect(snapshot.projects[0].isGit == true)
        #expect(snapshot.projects[1].name == "Plain")
        #expect(snapshot.projects[1].branch == nil)
        #expect(snapshot.projects[1].isGit == false)
    }
}

struct ClientAddressTests {
    @Test func believesForwardedForOnlyFromTrustedProxies() {
        #expect(
            ClientAddress.resolve(peer: "10.0.0.1", forwardedFor: "1.1.1.1, 192.168.1.20", trustedProxies: ["10.0.0.1"]) == "192.168.1.20")
        #expect(ClientAddress.resolve(peer: "10.0.0.9", forwardedFor: "192.168.1.20", trustedProxies: ["10.0.0.1"]) == "10.0.0.9")
        #expect(ClientAddress.resolve(peer: "10.0.0.1", forwardedFor: nil, trustedProxies: ["10.0.0.1"]) == "10.0.0.1")
        #expect(ClientAddress.resolve(peer: nil, forwardedFor: "1.2.3.4", trustedProxies: []) == "unknown")
    }

    @Test func trustedProxiesMayBeRanges() {
        let trusted = ["172.18.0.0/16", "10.0.0.9"]
        #expect(ClientAddress.resolve(peer: "172.18.0.7", forwardedFor: "192.168.1.20", trustedProxies: trusted) == "192.168.1.20")
        #expect(ClientAddress.resolve(peer: "172.19.0.7", forwardedFor: "192.168.1.20", trustedProxies: trusted) == "172.19.0.7")
        #expect(ClientAddress.matches("10.0.0.255", "10.0.0.0/24"))
        #expect(!ClientAddress.matches("10.0.1.0", "10.0.0.0/24"))
        #expect(ClientAddress.matches("1.2.3.4", "0.0.0.0/0"))
        #expect(!ClientAddress.matches("::1", "10.0.0.0/8"))
        #expect(!ClientAddress.matches("10.0.0.1", "10.0.0.0/33"))
    }

    @Test func logsCaseNamesOnly() {
        #expect(Connection.name(of: .hello(token: "secret", device: "x")) == "hello")
        #expect(Connection.name(of: .reply(sessionID: UUID(), text: "private prompt")) == "reply")
    }
}

struct BrokenPipeTests {
    /// A program that exits without reading its input mustn't take lnxbenchd down.
    @Test func inputToAProgramThatDoesntReadIt() async {
        let big = Data(repeating: 0x61, count: 1 << 20)
        for _ in 0..<20 { _ = await Subprocess.run(["true"], input: big) }
        #expect(await Subprocess.run(["sh", "-c", "exit 4"], input: big).status == 4)
    }
}

/// Claude Code's commands that need its terminal (checked against Claude
/// Code 2.1.332 on 2026-11-26: /usage, /status and /help open panels).
struct TerminalOnlyCommandTests {
    @Test func panelCommandsAreRefusedWithAReason() throws {
        let usage = try #require(Sessions.terminalOnlyProblem("/usage"))
        #expect(usage.contains("usage rings"))
        #expect(Sessions.terminalOnlyProblem("/cost") != nil)
        #expect(Sessions.terminalOnlyProblem(" /status ") != nil)
        #expect(Sessions.terminalOnlyProblem("/help") != nil)
        #expect(Sessions.terminalOnlyProblem("/mcp") != nil)
        #expect(Sessions.terminalOnlyProblem("/resume")?.contains("Past Sessions") == true)
        #expect(Sessions.terminalOnlyProblem("/model")?.contains("/model sonnet") == true)
        #expect(Sessions.terminalOnlyProblem("/login")?.contains("claude auth login") == true)
        #expect(Sessions.terminalOnlyProblem("/theme") != nil)
    }

    @Test func commandsThatPrintAndOrdinaryMessagesGoThrough() {
        for text in [
            "/rename Library app", "/rename", "/context", "/model haiku", "/effort high", "/compact", "/resume 1234",
            "/export notes.txt", "/my-own-command", "fix /usage in the docs", "/usage\nand more", "/",
        ] {
            #expect(Sessions.terminalOnlyProblem(text) == nil, "\(text)")
        }
    }

    // The bottom of the screens Claude Code drew (paths and ids left out).
    static let usagePanel = """
          Session
          Estimated cost:         $0.0000
          Usage:                  0 input, 0 output, 0 cache read, 0 cache write
          ←/→ to switch · f to fix 1 of 3 · d to show day · w to show week · Esc to close


        """
    static let helpPanel = """
        ▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
          Claude Code v2.1.332  general   commands   custom-commands
          For more help: https://code.claude.com/docs/en/overview
          ←/→ to switch · Esc to close
        """
    /// Claude Code 2.1.341 writes its hints in lowercase.
    static let helpPanelLowercase = """
          For more help: https://code.claude.com/docs/en/overview
          Something else? Use /feedback to report bugs or request features.
          ←/→ to switch · esc to close
        """
    static let closed = """
        ────────────────────────────────────────────────────────────────────────
        ❯ 
        ────────────────────────────────────────────────────────────────────────
          ⏵⏵ auto mode on (shift+tab to cycle) · ← 1 agent
        """

    @Test func anOpenPanelIsSeen() {
        let driver = ClaudeTerminalDriver()
        #expect(Sessions.hasPanelOpen(screen: Self.usagePanel, driver: driver))
        #expect(Sessions.hasPanelOpen(screen: Self.helpPanel, driver: driver))
        #expect(Sessions.hasPanelOpen(screen: Self.helpPanelLowercase, driver: driver))
        #expect(!Sessions.hasPanelOpen(screen: Self.closed, driver: driver))
        #expect(!Sessions.hasPanelOpen(screen: nil, driver: driver))
    }
}

/// Allow in a picker that isn't numbered (Claude Code 2.1.332's Artifact
/// delete confirmation, seen 2026-11-26).
struct YesNoPickerTests {
    static let delete = """
        ● Artifact(delete · https://claude.ai/artifact/x)
          ⎿  Waiting…
        ──────────────────────────────────────────────────────────────────────
         Permanently delete "lnxbenchd probe"?
         ❯ No
           Yes
         Esc to cancel · Tab to amend
        """

    @Test func yesIsFoundBelowNo() {
        #expect(Sessions.stepsToYes(in: Self.delete) == 1)
        let onYes = Self.delete.replacingOccurrences(of: " ❯ No\n   Yes", with: "   No\n ❯ Yes")
        #expect(Sessions.stepsToYes(in: onYes) == 0)
        let yesFirst = Self.delete.replacingOccurrences(of: " ❯ No\n   Yes", with: "   Yes\n ❯ No")
        #expect(Sessions.stepsToYes(in: yesFirst) == -1)
    }

    @Test func numberedPickersAndPlainScreensAreLeftAlone() {
        let numbered = """
             Do you want to proceed?
             ❯ 1. Yes
               2. Yes, and don't ask again for git commands
               3. No
            """
        #expect(Sessions.stepsToYes(in: numbered) == nil)
        #expect(Sessions.stepsToYes(in: TerminalOnlyCommandTests.closed) == nil)
        #expect(Sessions.stepsToYes(in: nil) == nil)
        // A cursor on something else (a plan's options, say) isn't a Yes/No picker.
        #expect(Sessions.stepsToYes(in: " ❯ Keep planning\n   Yes") == nil)
    }
}

/// `claude auth status`, as Claude Code 2.1.358 prints it (paths left out).
struct DoctorLoginTests {
    @Test func aLoginIsReadAfterAShellBanner() throws {
        let output = """
            ~ a banner from .bashrc ~
            {
              "loggedIn": true,
              "authMethod": "oauth_token",
              "apiProvider": "firstParty"
            }
            """
        let login = try #require(Doctor.claudeLogin(fromStatus: output))
        #expect(login.loggedIn)
        #expect(Doctor.describe(login).contains("CLAUDE_CODE_OAUTH_TOKEN"))
    }

    @Test func loggedOutSaysWhatToDo() throws {
        let login = try #require(Doctor.claudeLogin(fromStatus: #"{"loggedIn": false, "authMethod": "none"}"#))
        #expect(!login.loggedIn)
        #expect(Doctor.describe(login).contains("claude auth login"))
    }

    @Test func noAnswerIsUnknown() {
        #expect(Doctor.claudeLogin(fromStatus: "error: unknown command 'auth'") == nil)
    }
}

/// What a finished turn says, and notices Claude Code puts up between turns.
struct StopSummaryTests {
    /// The Stop hook names the final message, which the transcript may not
    /// have yet: that's the summary, not the transcript's last reply.
    @Test func theStopHooksOwnMessageIsTheSummary() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transcript = folder.appendingPathComponent("session.jsonl")
        try #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"35"}]}}"#.appending("\n")
            .write(to: transcript, atomically: true, encoding: .utf8)
        let id = UUID()
        try "done".write(to: folder.appendingPathComponent(id.uuidString), atomically: true, encoding: .utf8)
        let stop: [String: Any] = ["transcript_path": transcript.path, "last_assistant_message": "**Even**, as you said."]
        try JSONSerialization.data(withJSONObject: stop).write(to: folder.appendingPathComponent("\(id.uuidString).stop.json"))
        let details = try #require(StateReader().read(folder: folder)[id])
        #expect(details.summary == "Even, as you said.")
    }

    /// Claude Code 2.1.358 after a turn, from upstream's host tests.
    static let autocompact = """
        ● You picked Blue, and I created color.txt.

        ✻ Churned for 3s · done 8:26 AM


        ────────────────────────────────────────────────────────────
          Autocompact now defaults to 400k tokens

          Auto will now compact near 400k tokens instead of 1M. Quality should stay the same for most tasks at lower usage and
          cost, especially on long sessions. You can change your model's compaction threshold at any time with /autocompact.

          ❯ Apply (all models)
            Apply (Haiku 5.5 only)
            Keep 1M

          enter to confirm · esc to close
        """

    @Test func aNoticeBetweenTurnsReadsAsAQuestion() throws {
        #expect(ClaudeTerminalDriver().messageBox(in: Self.autocompact) == nil)
        let prompt = try #require(StartupPicker.prompt(in: Self.autocompact))
        // The heading and what it explains, as a startup picker's (upstream
        // puts the explanation under the first option instead).
        #expect(prompt.question.question.hasPrefix("Autocompact now defaults to 400k tokens\n\nAuto will now compact near 400k"))
        #expect(prompt.question.options.map(\.label) == ["Apply (all models)", "Apply (Haiku 5.5 only)", "Keep 1M"])
        #expect(prompt.answers.map(\.moves) == [[], [.downArrow], [.downArrow, .downArrow]])
    }
}

/// Keys from another device's view of a terminal, as tmux names them.
struct TerminalKeyNameTests {
    @Test func namedKeysWithModifiers() {
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.returnKey))) == "Enter")
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.tab), shift: true)) == "BTab")
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.left), option: true)) == "M-Left")
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.up), shift: true)) == "S-Up")
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.pageUp))) == "PPage")
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.forwardDelete))) == "DC")
        #expect(Tmux.tmuxName(of: TerminalKey(.character("c"), control: true)) == "C-c")
    }

    /// The Mac's own line editing becomes the terminal's; its other
    /// shortcuts (switch tabs, close) aren't the program's.
    @Test func theMacsShortcuts() {
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.left), command: true)) == "Home")
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.right), command: true)) == "End")
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.backspace), command: true)) == "C-u")
        #expect(Tmux.tmuxName(of: TerminalKey(.named(.tab), control: true)) == nil)
        #expect(Tmux.tmuxName(of: TerminalKey(.character("w"), command: true)) == nil)
        #expect(Tmux.tmuxName(of: TerminalKey(.character("a"))) == nil)
    }
}

/// Push tokens a phone asks to stop.
struct PushUnregisterTests {
    @Test func onlyTheDevicesOwnTokenIsForgotten() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-push-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let devices = PushDevices(stateDirectory: folder)
        let mine = String(repeating: "a", count: 64), theirs = String(repeating: "b", count: 64)
        devices.register(token: mine, device: "phone", sealed: true)
        devices.register(token: theirs, device: "other", sealed: true)
        devices.forget(token: theirs, device: "phone")
        #expect(devices.all.map(\.token).sorted() == [mine, theirs])
        devices.forget(token: mine, device: "phone")
        #expect(devices.all.map(\.token) == [theirs])
    }
}
