import BenchCore
import Foundation
import Hummingbird
import HummingbirdTesting
import HummingbirdWSTesting
import WSClient
import Logging
import NIOCore
import Synchronization
import Testing
@testable import BenchServer

/// The server end to end over a real WebSocket: frames encoded by lnxbenchd
/// and decoded with the app's own protocol types (copied in BenchCore).
@Suite(.serialized) struct ProtocolTests {
    struct Fixture {
        var server: Server
        let token: String
        let project: URL
    }

    func fixture(configFile: Bool = false) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-live-\(UUID().uuidString)")
        let project = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        // Never the real tmux server or the real Claude.
        let config = Config(
            name: "testhost", listenHost: "127.0.0.1", listenPort: 0,
            stateDirectory: root.appendingPathComponent("state"),
            projects: [.init(path: project.path, name: "Proj")],
            claudeCommand: "python3 \(shellQuote(SessionTests.fake))",
            tmuxSocket: "lnxbenchd-test-\(UUID().uuidString.prefix(8))",
            claudeConfigDirectory: root.appendingPathComponent("claude"))
        var logger = Logger(label: "test")
        logger.logLevel = .error
        var configPath: String?
        if configFile {
            configPath = root.appendingPathComponent("config.toml").path
            try Data("name = \"testhost\"\n\n[[project]]\npath = \"\(project.path)\"\nname = \"Proj\"\n".utf8)
                .write(to: URL(fileURLWithPath: configPath!))
        }
        var server = Server(config: config, logger: logger, configPath: configPath)
        server.tickInterval = .milliseconds(100)
        let token = try server.devices.pair(device: "tester")
        return Fixture(server: server, token: token, project: project)
    }

    /// What one connection got back: the messages, and how it was closed.
    struct Result {
        var messages: [ServerMessage] = []
        var close: WebSocketCloseFrame?
    }

    /// Sends `messages`, then reads until `count` replies have come or the
    /// server closes. `whileOpen` runs after the replies, still connected.
    func talk(
        _ server: Server, send messages: [ClientMessage], count: Int = .max,
        whileOpen: (@Sendable () async throws -> Void)? = nil,
        thenRead more: Int = 0,
        until: (@Sendable (ServerMessage) -> Bool)? = nil
    ) async throws -> Result {
        let received = Mutex<[ServerMessage]>([])
        let close = try await server.makeApplication().test(.live) { client in
            try await client.ws("/ws", configuration: .init(maxFrameSize: 32 << 20)) { inbound, outbound, _ in
                for message in messages {
                    try await outbound.write(.binary(ByteBuffer(bytes: try CompanionCoding.encoder.encode(message))))
                }
                var iterator = inbound.messages(maxSize: 32 << 20).makeAsyncIterator()
                func next() async throws -> Bool {
                    guard let frame = try await iterator.next() else { return false }
                    let data =
                        switch frame {
                        case .binary(let buffer): Data(buffer.readableBytesView)
                        case .text(let text): Data(text.utf8)
                        }
                    let decoded = try CompanionCoding.decoder.decode(ServerMessage.self, from: data)
                    received.withLock { $0.append(decoded) }
                    return true
                }
                var got = 0
                while got < count, try await next() {
                    got += 1
                    if let until, let last = received.withLock({ $0.last }), until(last) { break }
                }
                if let whileOpen {
                    try await whileOpen()
                    for _ in 0..<more { guard try await next() else { break } }
                }
            }
        }
        return Result(messages: received.withLock { $0 }, close: close)
    }

    @Test func helloGetsWelcomeIconsAndProjects() async throws {
        let f = try fixture()
        let result = try await talk(f.server, send: [.hello(token: f.token, device: "Test Mac")], count: 3)
        #expect(result.messages.count == 3)
        guard case .welcome(let name, let version, let features, let appVersion) = result.messages.first else {
            Issue.record("expected welcome first, got \(result.messages)")
            return
        }
        #expect(name == "testhost")
        #expect(version == companionProtocolVersion)
        #expect(features == f.server.offeredFeatures)
        #expect(features?.contains(CompanionFeature.dashboard) == true)
        #expect(appVersion == "lnxbenchd \(LnxbenchdVersion.string)")
        guard case .icons(let icons) = result.messages[1] else { Issue.record("expected icons"); return }
        #expect(icons.isEmpty)
        guard case .projects(let snapshot) = result.messages[2] else { Issue.record("expected projects"); return }
        #expect(snapshot.projects.map(\.name) == ["Proj"])
        #expect(snapshot.projects[0].id == Projects.id(for: f.project.path))
        #expect(snapshot.projects[0].path == f.project.path)
        #expect(snapshot.projects[0].activity == .idle)
    }

    @Test func aWrongTokenIsRejectedAndClosed() async throws {
        let f = try fixture()
        let result = try await talk(f.server, send: [.hello(token: "not-the-token", device: "x")])
        #expect(result.messages.count == 1)
        guard case .error(let text) = result.messages.first else { Issue.record("expected error"); return }
        // The app looks for this exact text to ask for a new pairing.
        #expect(text == PairingInfo.rejectedMessage)
        #expect(result.close?.closeCode == .policyViolation)
    }

    @Test func nothingButHelloIsAnsweredFirst() async throws {
        let f = try fixture()
        let result = try await talk(
            f.server, send: [.ping, .pastSessions(projectID: UUID()), .hello(token: f.token, device: "x"), .ping], count: 4)
        guard case .welcome = result.messages.first else { Issue.record("expected welcome first, got \(result.messages)"); return }
        guard case .pong = result.messages.last else { Issue.record("expected pong last, got \(result.messages)"); return }
    }

    @Test func unsupportedRequestsGetAProblem() async throws {
        let f = try fixture()
        let session = UUID()
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x"),
                .newClaudeTab(projectID: UUID(), prompt: "hi"),
                .reply(sessionID: session, text: "hello"),
                .watchTranscript(sessionID: session),
            ], count: 6)
        #expect(result.messages.count == 6)
        guard case .problem(let text) = result.messages[3] else { Issue.record("expected problem, got \(result.messages[3])"); return }
        #expect(text == "That project isn't on testhost any more.")
        guard case .sent(let id, let ok, let problem) = result.messages[4] else {
            Issue.record("expected sent, got \(result.messages[4])"); return
        }
        #expect(id == session && !ok)
        #expect(problem == "That session has ended.")
        guard case .transcript(let id2, let messages, let replaces, _) = result.messages[5] else {
            Issue.record("expected transcript"); return
        }
        #expect(id2 == session && messages.isEmpty && replaces)
    }

    @Test func aNewTabStartsAndItsConversationFollows() async throws {
        let f = try fixture()
        let sessions = f.server.sessions
        let projectID = Projects.id(for: f.project.path)
        // Start a tab, wait for its first turn, then open its conversation.
        let result = try await talk(
            f.server, send: [.hello(token: f.token, device: "x"), .newClaudeTab(projectID: projectID, prompt: "hi from the test")],
            count: 5,
            whileOpen: {
                let deadline = Date.now.addingTimeInterval(10)
                while Date.now < deadline {
                    await sessions.refresh(force: true)
                    if await sessions.companionSessions(projectPath: f.project.path).first?.activity == .done { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }, thenRead: 0)
        // Found wherever it lands: under load, the tick's sidebar update can come first.
        let started = result.messages.lazy.compactMap { message -> (UUID, UUID)? in
            if case .started(let project, let id) = message { return (project, id) }
            return nil
        }.first
        guard let (project, id) = started else {
            Issue.record("expected started, got \(result.messages)"); return
        }
        #expect(project == projectID)
        // The sidebar sent after it lists the new tab.
        let after = result.messages.lazy.compactMap { message -> ProjectsSnapshot? in
            if case .projects(let snapshot) = message, snapshot.projects.first?.sessions.isEmpty == false { return snapshot }
            return nil
        }.first
        guard let snapshot = after else {
            Issue.record("expected projects with the tab, got \(result.messages)"); return
        }
        #expect(snapshot.projects.first?.sessions.map(\.id) == [id])

        let watched = try await talk(f.server, send: [.hello(token: f.token, device: "x"), .watchTranscript(sessionID: id)], count: 4)
        guard case .transcript(let tab, let messages, let replaces, _) = watched.messages[3] else {
            Issue.record("expected transcript, got \(watched.messages)")
            return
        }
        #expect(tab == id && replaces)
        #expect(messages.map(\.text) == ["hi from the test", "You said: hi from the test"])

        #expect(await sessions.close(id))
        await sessions.tmux.killServer()
        let folder = (ProcessInfo.processInfo.environment["TMUX_TMPDIR"] ?? "/tmp") + "/tmux-\(getuid())"
        try? FileManager.default.removeItem(atPath: folder + "/" + sessions.tmux.socket)
    }

    @Test func changesAndFilesOverTheWire() async throws {
        let f = try fixture()
        try Data("hello\n".utf8).write(to: f.project.appendingPathComponent("a.txt"))
        let id = Projects.id(for: f.project.path)
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x"), .watchChanges(projectID: id),
                .watchFiles(projectID: id), .readFile(projectID: id, path: "a.txt"),
                .readFile(projectID: id, path: "../a.txt"),
            ], count: 8)
        guard case .changes(let changesID, let changes) = result.messages[3] else {
            Issue.record("expected changes, got \(result.messages[3])"); return
        }
        #expect(changesID == id && !changes.isRepository)
        guard case .files(_, let listing) = result.messages[4] else { Issue.record("expected files, got \(result.messages[4])"); return }
        #expect(listing.paths == ["a.txt"])
        guard case .fileRevision = result.messages[5] else { Issue.record("expected fileRevision, got \(result.messages[5])"); return }
        guard case .file(_, "a.txt", let content) = result.messages[6] else {
            Issue.record("expected the file, got \(result.messages[6])"); return
        }
        #expect(content == .text("hello\n"))
        guard case .file(_, "../a.txt", let refused) = result.messages[7] else {
            Issue.record("expected a refusal, got \(result.messages[7])"); return
        }
        #expect(refused == .missing)
    }

    /// A file a part at a time, as a phone plays a video: only files the
    /// list offers.
    @Test func filePartsOverTheWire() async throws {
        let f = try fixture()
        try Data("0123456789".utf8).write(to: f.project.appendingPathComponent("clip.mp4"))
        let id = Projects.id(for: f.project.path)
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x"), .readFilePart(projectID: id, path: "clip.mp4", offset: 2, length: 4),
                .readFilePart(projectID: id, path: "../clip.mp4", offset: 0, length: 4),
            ], count: 5)
        guard case .filePart(_, "clip.mp4", 2, 4, let part, nil) = result.messages[3] else {
            Issue.record("expected a part, got \(result.messages[3])"); return
        }
        #expect(part?.data == Data("2345".utf8))
        #expect(part?.total == 10)
        guard case .filePart(_, "../clip.mp4", _, _, nil, let problem) = result.messages[4] else {
            Issue.record("expected a refusal, got \(result.messages[4])"); return
        }
        #expect(problem != nil)
    }

    /// Pages made as files in the project's `.bench/artifacts`: listed with
    /// the project's artifacts for clients that can open them, and sent
    /// whole when asked for. Nothing else on the host is.
    @Test func localPagesOverTheWire() async throws {
        let f = try fixture()
        let pages = f.project.appendingPathComponent(LocalArtifacts.folder)
        try FileManager.default.createDirectory(at: pages, withIntermediateDirectories: true)
        let info = LocalArtifacts.Info(title: "Settings redesign", agent: "claude", created: .now)
        let html = "<!doctype html><head>\(info.metaTag)<title>Settings redesign</title></head><body>Hi</body>"
        try Data(html.utf8).write(to: pages.appendingPathComponent("settings-redesign.html"))
        try Data("<p>secret</p>".utf8).write(to: f.project.appendingPathComponent("outside.html"))
        let id = Projects.id(for: f.project.path)
        let page = pages.appendingPathComponent("settings-redesign.html").standardizedFileURL.absoluteString
        let outside = f.project.appendingPathComponent("outside.html").absoluteString
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x"), .features([CompanionFeature.artifacts, CompanionFeature.artifactPages]),
                .artifacts(projectID: id), .artifactPage(projectID: id, url: outside), .artifactPage(projectID: id, url: page),
            ],
            until: { if case .artifactPage(_, let page) = $0 { return page.html != nil } else { return false } })
        let links = result.messages.compactMap { if case .artifacts(_, let links) = $0 { links } else { nil } }.first
        #expect(links?.map(\.url) == [page])
        #expect(links?.first?.title == "Settings redesign")
        #expect(links?.first?.agentName == "Claude")
        #expect(links?.first?.isLocal == true)
        let answers = result.messages.compactMap { if case .artifactPage(_, let page) = $0 { page } else { nil } }
        #expect(answers.count == 2)
        #expect(answers.first?.html == nil && answers.first?.problem != nil)
        #expect(answers.last?.html == html)
        #expect(answers.last?.revision.isEmpty == false)
    }

    /// Automations from a paired device: the list after `features`, and
    /// again after each change. Running them is in WorktreeTests.
    @Test func automationsOverTheWire() async throws {
        let f = try fixture()
        let id = Projects.id(for: f.project.path)
        let sweep = Automation(name: "Sweep", prompt: "Sweep up", projectID: id, schedule: AutomationSchedule(every: .day, hour: 7))
        let elsewhere = Automation(name: "Elsewhere", prompt: "x", projectID: UUID(), schedule: AutomationSchedule(every: .hour))
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x"), .features([CompanionFeature.automations]), .saveAutomation(sweep),
                .setAutomationPaused(id: sweep.id, paused: true), .removeAutomation(id: sweep.id), .saveAutomation(elsewhere),
            ],
            until: { if case .problem = $0 { true } else { false } })
        let lists = result.messages.compactMap { if case .automations(let list) = $0 { list } else { nil } }
        #expect(lists.map { $0.automations.map(\.name) } == [[], ["Sweep"], ["Sweep"], []])
        #expect(lists[1].automations.first?.isPaused == false && lists[2].automations.first?.isPaused == true)
        #expect(result.messages.contains { if case .problem("That project isn't on testhost any more.") = $0 { true } else { false } })
        #expect(await f.server.automations.all.isEmpty)
    }

    /// A Mac showing a tab's terminal: the whole screen first, then rows
    /// as they change, with keys typed from there. Keys for a terminal it
    /// isn't showing go nowhere.
    @Test func aTerminalOverTheWire() async throws {
        let f = try fixture()
        let sessions = f.server.sessions
        do {
            try await terminalOverTheWire(f, sessions)
        } catch {
            await sessions.tmux.killServer()
            throw error
        }
        await sessions.tmux.killServer()
    }

    private func terminalOverTheWire(_ f: Fixture, _ sessions: Sessions) async throws {
        let id = try await sessions.start(projectPath: f.project.path, prompt: nil)
        let other = try await sessions.start(projectPath: f.project.path, prompt: nil)
        for tab in [id, other] {
            for _ in 0..<100 where await sessions.companionSession(id: tab)?.canReply != true {
                await sessions.refresh(force: true)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x"), .features([CompanionFeature.terminal]),
                .terminalInput(sessionID: other, input: .typed("unseen")),
                .watchTerminal(sessionID: id), .terminalInput(sessionID: id, input: .typed("over the wire")),
                .terminalInput(sessionID: id, input: .key(TerminalKey(.named(.returnKey)))),
            ],
            until: { message in
                guard case .terminal(_, let update) = message else { return false }
                return update.rows.contains { $0.text.contains("You said: over the wire") }
            })
        var screen: TerminalScreen?
        var updates: [TerminalScreenUpdate] = []
        for case .terminal(let sessionID, let update) in result.messages {
            #expect(sessionID == id)
            updates.append(update)
            screen = update.applied(to: screen)
        }
        #expect(updates.first?.isWhole == true)
        #expect(updates.dropFirst().contains { !$0.isWhole })
        #expect(screen?.rows.contains { $0.contains("You said: over the wire") } == true)
        let unseen = await sessions.tmux.screen(other) ?? ""
        #expect(!unseen.contains("unseen"))
    }

    @Test func openFilesGetTheirColorsAfterTheText() async throws {
        let f = try fixture()
        let text = "struct Box { let size = 42 }\n"
        try Data(text.utf8).write(to: f.project.appendingPathComponent("Box.swift"))
        try Data("plain\n".utf8).write(to: f.project.appendingPathComponent("notes.txt"))
        let id = Projects.id(for: f.project.path)
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x"), .features([CompanionFeature.codeReview]),
                .readFile(projectID: id, path: "Box.swift"), .readFile(projectID: id, path: "notes.txt"), .ping,
            ], count: 7)
        let kinds = result.messages.dropFirst(3).map { message -> String in
            switch message {
            case .file(_, let path, _): "file \(path)"
            case .fileCode(_, let path, let runs): "code \(path) \(runs.isEmpty ? "none" : "some")"
            case .pong: "pong"
            default: "\(message)"
            }
        }
        // Text first, then its colors; nothing for a file with no grammar.
        #expect(kinds == ["file Box.swift", "code Box.swift some", "file notes.txt", "pong"])
    }

    @Test func aFileTabSavesOnlyListedFilesInsideTheProject() async throws {
        let f = try fixture()
        let outside = f.project.deletingLastPathComponent().appendingPathComponent("outside.txt")
        try Data("keep\n".utf8).write(to: outside)
        try Data("hello\n".utf8).write(to: f.project.appendingPathComponent("a.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: f.project.appendingPathComponent("a.txt").path)
        try FileManager.default.createSymbolicLink(
            atPath: f.project.appendingPathComponent("link.txt").path, withDestinationPath: outside.path)
        let id = Projects.id(for: f.project.path)
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x"),
                .writeFile(projectID: id, path: "a.txt", text: "changed\n"),
                .writeFile(projectID: id, path: "../outside.txt", text: "no"),
                .writeFile(projectID: id, path: "link.txt", text: "no"),
                .writeFile(projectID: id, path: "new.txt", text: "no"),
                .writeFile(projectID: UUID(), path: "a.txt", text: "no"),
            ], count: 8)
        let answers = result.messages.compactMap { message -> (String, String?)? in
            guard case .fileSaved(_, let path, let problem) = message else { return nil }
            return (path, problem)
        }
        #expect(answers.map(\.0) == ["a.txt", "../outside.txt", "link.txt", "new.txt", "a.txt"])
        #expect(answers[0].1 == nil)
        #expect(answers[1].1 == "It's no longer in the project.")
        // Refused: by the list, or else by where the link really goes.
        #expect(answers[2].1 != nil)
        #expect(answers[3].1 == "It's no longer in the project.")
        #expect(answers[4].1 == "That project isn't on testhost any more.")
        #expect(try String(contentsOf: f.project.appendingPathComponent("a.txt"), encoding: .utf8) == "changed\n")
        let mode =
            try FileManager.default.attributesOfItem(atPath: f.project.appendingPathComponent("a.txt").path)[.posixPermissions] as? Int
        #expect(mode == 0o640)
        #expect(try String(contentsOf: outside, encoding: .utf8) == "keep\n")
        #expect(!FileManager.default.fileExists(atPath: f.project.appendingPathComponent("new.txt").path))
    }

    @Test func withoutAConfigFileBrowsingIsntAnswered() async throws {
        let f = try fixture()
        let result = try await talk(
            f.server, send: [.hello(token: f.token, device: "x"), .browseFolder(path: nil), .ping], count: 4)
        guard case .pong = result.messages.last else { Issue.record("expected only a pong, got \(result.messages)"); return }
    }

    @Test func aClientBrowsesFoldersAndAddsAProject() async throws {
        let f = try fixture(configFile: true)
        let root = f.project.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("other/inner"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        #expect(f.server.offeredFeatures.contains(CompanionFeature.addProject))
        let other = root.appendingPathComponent("other").path
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x"),
                .browseFolder(path: root.path),
                .addProject(path: other),
                .addProject(path: other + "/"),
                .addProject(path: root.appendingPathComponent("missing").path),
            ], count: 10)
        let listing = result.messages.compactMap { message -> FolderListing? in
            guard case .folder(let listing) = message else { return nil }
            return listing
        }.first
        #expect(listing?.path == root.path)
        #expect(listing?.folders.contains("other") == true && listing?.folders.contains("proj") == true)
        #expect(listing?.folders.contains(".hidden") == false)
        let added = result.messages.compactMap { message -> (String, UUID?, String?)? in
            guard case .projectAdded(let path, let id, let problem) = message else { return nil }
            return (path, id, problem)
        }
        #expect(added.count == 3)
        #expect(added[0].0 == other && added[0].1 == Projects.id(for: other) && added[0].2 == nil)
        // Again: the same project, no second entry.
        #expect(added[1].1 == Projects.id(for: other) && added[1].2 == nil)
        #expect(added[2].1 == nil && added[2].2?.hasPrefix("There's no folder at") == true)
        #expect(f.server.projects.projects.map(\.path) == [f.project.path, other])
        let text = try String(contentsOfFile: f.server.configPath!, encoding: .utf8)
        #expect(text.components(separatedBy: "[[project]]").count == 3)
        // The sidebar that followed has it.
        let last = result.messages.last { if case .projects = $0 { true } else { false } }
        guard case .projects(let snapshot)? = last else { Issue.record("expected projects"); return }
        #expect(snapshot.projects.contains { $0.path == other })
    }

    /// A device whose hello accepts them gets icons as a list it asks
    /// from, and after the first project list only what changed. It's
    /// never sent compressed messages.
    @Test func lessForDevicesThatReadIt() async throws {
        let f = try fixture(configFile: true)
        try FileManager.default.createDirectory(at: f.project.appendingPathComponent(".bench"), withIntermediateDirectories: true)
        try Self.tinyPNG.write(to: f.project.appendingPathComponent(".bench/icon.png"))
        let id = Projects.id(for: f.project.path)
        let other = f.project.deletingLastPathComponent().appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let accepts = [CompanionFeature.iconList, CompanionFeature.deflate, CompanionFeature.projectChanges]
        let result = try await talk(
            f.server,
            send: [
                .hello(token: f.token, device: "x", accepts: accepts), .wantIcons([id]), .addProject(path: other.path),
            ],
            until: { if case .projectChanges = $0 { true } else { false } })
        guard case .iconList(let hashes) = result.messages[1] else { Issue.record("expected an icon list"); return }
        #expect(Array(hashes.keys) == [id])
        guard case .projects(let first) = result.messages[2] else { Issue.record("expected a whole list first"); return }
        let someIcons = result.messages.compactMap { if case .someIcons(let icons) = $0 { icons } else { nil } }
        // What it asked for, matching the list's hash.
        #expect(someIcons.count == 1 && someIcons.first?.keys.first == id)
        #expect(someIcons.first?[id].map(IconHash.of) == hashes[id])
        guard case .projectChanges(let update)? = result.messages.last else { Issue.record("expected a change"); return }
        let now = try #require(update.applied(to: first))
        #expect(Set(now.projects.map(\.path)) == [f.project.path, other.path])
        #expect(update.projects.map(\.path) == [other.path])
        // One whole list, the first; changes after it.
        #expect(result.messages.filter { if case .projects = $0 { true } else { false } }.count == 1)
    }

    /// An older app, without `accepts`, gets everything whole as before.
    @Test func olderAppsGetTheWholeList() async throws {
        let f = try fixture(configFile: true)
        let other = f.project.deletingLastPathComponent().appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let result = try await talk(
            f.server, send: [.hello(token: f.token, device: "x"), .addProject(path: other.path)],
            until: { if case .projects(let list) = $0 { list.projects.count == 2 } else { false } })
        #expect(!result.messages.contains { if case .projectChanges = $0 { true } else { false } })
        #expect(!result.messages.contains { if case .iconList = $0 { true } else { false } })
    }

    @Test func withoutAConfigFileProjectsCantBeAdded() throws {
        let f = try fixture()
        #expect(!f.server.offeredFeatures.contains(CompanionFeature.addProject))
        #expect(f.server.addProject(path: f.project.path).problem != nil)
    }

    @Test func rowsCountUncommittedLines() async throws {
        let f = try fixture()
        func git(_ arguments: String...) async {
            _ = await Subprocess.run(["git", "-C", f.project.path, "-c", "user.name=t", "-c", "user.email=t@t"] + arguments)
        }
        await git("init", "-q")
        try Data("one\ntwo\n".utf8).write(to: f.project.appendingPathComponent("a.txt"))
        await git("add", "a.txt")
        await git("commit", "-q", "-m", "first")
        try Data("one\nthree\nfour\n".utf8).write(to: f.project.appendingPathComponent("a.txt"))
        let project = try #require(await f.server.projects.snapshot().projects.first)
        #expect(project.uncommittedAdditions == 2)
        #expect(project.uncommittedDeletions == 1)
    }

    @Test func aSilentConnectionIsClosed() async throws {
        var f = try fixture()
        f.server.helloTimeout = 0.3
        let result = try await talk(f.server, send: [])
        #expect(result.messages.isEmpty)
        #expect(result.close?.closeCode == .policyViolation)
    }

    @Test func guessingIsSlowedButPairedDevicesGetIn() async throws {
        var f = try fixture()
        f.server.throttleDelay = .milliseconds(600)
        for _ in 0..<HelloThrottle.limit {
            let result = try await talk(f.server, send: [.hello(token: "guess", device: "x")])
            #expect(result.messages.count == 1)
        }
        // Throttled now: the right token still gets in at once (everyone
        // behind one proxy shares the address)...
        let start = ContinuousClock.now
        let paired = try await talk(f.server, send: [.hello(token: f.token, device: "x")], count: 3)
        guard case .welcome = paired.messages.first else { Issue.record("expected welcome, got \(paired.messages)"); return }
        #expect(ContinuousClock.now - start < .milliseconds(600))
        // ...and a wrong one waits for its refusal.
        let slow = ContinuousClock.now
        let guess = try await talk(f.server, send: [.hello(token: "guess", device: "x")])
        guard case .error(let text) = guess.messages.first else { Issue.record("expected error"); return }
        #expect(text == PairingInfo.rejectedMessage)
        #expect(ContinuousClock.now - slow >= .milliseconds(600))
        #expect(guess.close?.closeCode == .policyViolation)
    }

    @Test func revokingDropsTheConnection() async throws {
        let f = try fixture()
        let devices = f.server.devices
        let result = try await talk(
            f.server, send: [.hello(token: f.token, device: "x")], count: 3,
            whileOpen: { try devices.revoke(device: "tester") }, thenRead: 5)
        #expect(result.messages.count == 4)
        guard case .error(let text) = result.messages.last else { Issue.record("expected error, got \(result.messages)"); return }
        #expect(text == PairingInfo.rejectedMessage)
        #expect(result.close?.closeCode == .policyViolation)
    }
}
