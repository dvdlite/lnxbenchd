import BenchCore
import BenchSyntax
import Foundation
import Hummingbird
import HTTPTypes
import HummingbirdWebSocket
import Logging
import NIOCore

public enum LnxbenchdVersion {
    /// YYYY.MM.DD, with -2, -3 for later releases the same day.
    public static let string = "2026.12.30"
}

/// The companion server: `wss://<host>/ws` as Workbench on a Mac serves
/// it, with plain `ws://` here and TLS in front.
public struct Server: Sendable {
    public let config: Config
    public let devices: DeviceStore
    public let projects: Projects
    public let sessions: Sessions
    /// Changes, diffs and files for what clients have open.
    public let repos: Repos
    /// Reads session files for the day timeline, keeping its place in each.
    let dayReader = DayReader()
    /// Token use priced at API rates, for the Usage page.
    let usage: UsageLedger
    /// Pictures in conversations, made small for phones.
    let previews = ImagePreviews()
    /// Phones that want notifications, and what tells them.
    public let pushDevices: PushDevices
    public let notifier: Notifier
    /// Prompts sent to a new agent on a schedule (D-019).
    let automations: Automations
    /// Lock screen dashboards, and how much they show (follows the config).
    public let dashboards: Dashboards
    let dashboardLevel: Shared<DashboardLevel>
    let gate = HelloGate()
    let logger: Logger

    /// The largest frame either side sends, as the clients allow.
    static let maxMessageSize = 32 << 20
    /// What lnxbenchd offers beyond the protocol version. Grows as features land.
    static let features = [
        CompanionFeature.keepalive, CompanionFeature.results, CompanionFeature.turnTimes,
        CompanionFeature.interrupt, CompanionFeature.paging, CompanionFeature.agentLifecycle,
        CompanionFeature.queue, CompanionFeature.editQueue, CompanionFeature.sendNow, CompanionFeature.agents,
        CompanionFeature.slashCommands, CompanionFeature.planUsage, CompanionFeature.branchControls,
        CompanionFeature.codeReview, CompanionFeature.notificationPrefs,
        CompanionFeature.imagePreviews, CompanionFeature.editFiles, CompanionFeature.placement,
        CompanionFeature.artifacts, CompanionFeature.day, CompanionFeature.previews, CompanionFeature.usage,
        CompanionFeature.shortcuts, CompanionFeature.sideQuestions, CompanionFeature.sendTasks, CompanionFeature.fileParts,
        CompanionFeature.artifactPages, CompanionFeature.automations, CompanionFeature.terminal, CompanionFeature.commands,
        CompanionFeature.pushUnregister,
    ]
    /// What this server offers: `features`, with the lock screen dashboard
    /// unless it's turned off, and adding projects and the project menu
    /// (renaming and removing write the config) when it knows its config
    /// file.
    var offeredFeatures: [String] {
        Self.features + (dashboardLevel.withLock { $0 } == .off ? [] : [CompanionFeature.dashboard])
            + (configPath == nil ? [] : [CompanionFeature.addProject, CompanionFeature.projectMenu])
    }
    /// The config file, which projects added from a client are written to.
    /// Nil (tests) means clients can't add projects.
    public let configPath: String?
    /// One config change at a time.
    let configEdits = Shared(0)
    /// How often a connection rebuilds the sidebar, follows transcripts
    /// and checks its timers.
    var tickInterval: Duration = .seconds(1)
    /// How long a wrong token waits for its answer once its address has
    /// failed too often.
    var throttleDelay: Duration = .seconds(5)
    /// How long a connection has to say hello.
    var helloTimeout: TimeInterval = 15
    /// How long a client that pings may stay silent.
    var silenceTimeout: TimeInterval = 60

    public init(config: Config, logger: Logger, configPath: String? = nil) {
        self.config = config
        self.configPath = configPath
        devices = DeviceStore(stateDirectory: config.stateDirectory)
        sessions = Sessions(
            stateDirectory: config.stateDirectory, tmuxSocket: config.tmuxSocket, claudeCommand: config.claudeCommand,
            claudeHome: config.claudeConfigDirectory, trustsProjectFolders: config.trustProjectFolders)
        repos = Repos(stateDirectory: config.stateDirectory)
        usage = UsageLedger(stateDirectory: config.stateDirectory, claudeHome: config.claudeConfigDirectory)
        projects = Projects(
            config.projects, sessions: sessions, worktrees: WorktreeStore(stateDirectory: config.stateDirectory), repos: repos,
            settings: ProjectSettings(stateDirectory: config.stateDirectory))
        projects.setShortcuts(config.shortcuts, devButton: config.devButton)
        pushDevices = PushDevices(stateDirectory: config.stateDirectory)
        notifier = Notifier(
            devices: pushDevices, pairedDevices: devices, relay: config.pushRelay.map(PushRelay.init),
            host: config.publicHost)
        dashboards = Dashboards(relay: config.pushRelay.map(PushRelay.init))
        dashboardLevel = Shared(config.dashboard)
        automations = Automations(file: config.stateDirectory.appendingPathComponent("automations.json"))
        self.logger = logger
    }

    /// Follows `config.toml`: when it changes, the projects change with
    /// it (other settings need a restart). A file that doesn't parse is
    /// logged and the projects stay as they were.
    public func followConfig(at path: String, every interval: Duration = .seconds(2)) async {
        func stamp() -> String? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
            return "\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)/\(attributes[.size] as? Int ?? 0)"
        }
        // Read on the first round too: the file may have changed since
        // the server loaded it.
        var last: String?
        while !Task.isCancelled {
            try? await Task.sleep(for: interval)
            let now = stamp()
            guard now != last else { continue }
            last = now
            do {
                let config = try Config.load(path: path)
                let change = projects.replace(with: config.projects)
                projects.setShortcuts(config.shortcuts, devButton: config.devButton)
                for added in change.added { logger.info("project added", metadata: ["path": .string(added)]) }
                for removed in change.removed { logger.info("project removed", metadata: ["path": .string(removed)]) }
                let before = dashboardLevel.withLock { level in
                    defer { level = config.dashboard }
                    return level
                }
                if before != config.dashboard { logger.info("lock screen dashboard: \(config.dashboard.rawValue)") }
            } catch {
                logger.error("config changed but can't be used, keeping the projects as they were: \(error)")
            }
        }
    }

    /// Adds a folder on this host as a project, for a client's folder
    /// picker: writes it to the config file and takes it at once (the
    /// config watcher then finds nothing new). A folder that already is
    /// one answers with it. After upstream's `CompanionServer` `addProject`.
    public func addProject(path: String) -> (path: String, projectID: UUID?, problem: String?) {
        let full = FolderListing.expand(path, home: Paths.home)
        guard let configPath else { return (full, nil, "\(config.name) can't add projects from here. Use lnxbenchd project add.") }
        return configEdits.withLock { _ in
            do {
                let text = (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? ""
                do {
                    let result = try ConfigEditing.adding(path: full, name: nil, to: text)
                    try ConfigEditing.save(result.text, to: configPath)
                    logger.info("project added from a client", metadata: ["path": .string(full)])
                } catch ConfigEditing.Problem.alreadyThere {
                    // Fine: answer with the one that's there.
                }
                let loaded = try Config.load(path: configPath)
                projects.replace(with: loaded.projects)
                guard let project = loaded.projects.first(where: { ConfigEditing.absolute($0.path) == full }) else {
                    return (full, nil, "Couldn't add \(full).")
                }
                return (full, Projects.id(for: project.path), nil)
            } catch ConfigEditing.Problem.notAFolder {
                return (full, nil, "There's no folder at \(full) on \(config.name).")
            } catch {
                logger.error("couldn't add a project: \(error)")
                return (full, nil, "Couldn't add \(full): \(error)")
            }
        }
    }

    /// Changes the config file and takes its projects at once (the config
    /// watcher then finds nothing new). `edit` gets the text and returns
    /// the new text. Nil, or what went wrong.
    func editConfig(_ what: String, _ edit: (String) throws -> String) -> String? {
        guard let configPath else { return "\(config.name) can't change its projects from here." }
        return configEdits.withLock { _ in
            do {
                let text = (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? ""
                try ConfigEditing.save(try edit(text), to: configPath)
                projects.replace(with: try Config.load(path: configPath).projects)
                return nil
            } catch {
                logger.error("couldn't \(what): \(error)")
                return "Couldn't \(what): \(error)"
            }
        }
    }

    /// Names a configured project. An empty name, or its folder's, goes
    /// back to the folder's. After upstream's `AppStore.renameProject`.
    public func renameProject(_ id: UUID, to name: String) -> String? {
        guard let project = projects.configured(id) else { return "That project isn't on \(config.name) any more." }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let custom = trimmed.isEmpty || trimmed == URL(fileURLWithPath: project.path).lastPathComponent ? nil : trimmed
        guard custom != project.name else { return nil }
        let problem = editConfig("rename \(project.path)") { try ConfigEditing.renaming(path: project.path, to: custom, in: $0) }
        if problem == nil { logger.info("project renamed from a client", metadata: ["path": .string(project.path)]) }
        return problem
    }

    /// Takes a project out of lnxbenchd: out of the config, with its tabs
    /// and its worktrees' tabs closed, as the Mac's confirmation says. Its
    /// folder, and the worktrees' folders, stay. After upstream's
    /// `AppStore.removeProject`.
    public func removeProject(_ id: UUID) async -> String? {
        guard let project = projects.configured(id) else { return "That project isn't on \(config.name) any more." }
        let folders = [project.path] + projects.everyFolder().filter { projects.root(of: $0.id)?.path == project.path }.map(\.path)
        if let problem = editConfig("remove \(project.path)", { try ConfigEditing.removing(project.path, from: $0).text }) {
            return problem
        }
        for folder in Set(folders) {
            for tab in await sessions.tabs(inProject: folder) { _ = await sessions.close(tab) }
        }
        projects.settings.forget(project.path)
        logger.info("project removed from a client", metadata: ["path": .string(project.path)])
        return nil
    }

    /// Takes a worktree made outside Workbench off the sidebar, closing its
    /// tabs, and keeps it off. Its folder and branch stay. After upstream's
    /// `AppStore.hideExternalWorktree`.
    public func hideExternalWorktree(_ id: UUID) async {
        guard let worktree = projects.externalWorktree(id) else { return }
        projects.settings.hide(worktree.path, under: worktree.parentPath)
        projects.relist(worktree.parentPath)
        for tab in await sessions.tabs(inProject: worktree.path) { _ = await sessions.close(tab) }
        logger.info("hid a worktree", metadata: ["path": .string(worktree.path)])
    }

    /// Starts an agent on its own branch of a configured project: makes the
    /// worktree, copies the `.env` files, and opens a Claude tab there with
    /// `prompt`. After upstream's `CompanionSnapshots.startAgent` and
    /// `AgentLauncher.start`. Returns the worktree's project id and the tab.
    public func startAgent(
        parentID: UUID, prompt: String, branch: String, base: String?, model: String? = nil, effort: EffortLevel? = nil
    ) async throws -> (project: UUID, tab: UUID) {
        // A worktree's own menu starts one from its parent, as on the Mac.
        let parentPath = projects.root(of: parentID)?.path
        guard let parentPath else { throw Worktrees.Failure(message: "That project isn't on \(config.name) any more.") }
        guard await Git.info(at: parentPath) != nil else {
            throw Worktrees.Failure(message: "\(URL(fileURLWithPath: parentPath).lastPathComponent) isn't a git repository.")
        }
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = branch.trimmingCharacters(in: .whitespaces).isEmpty ? BranchNames.suggest(from: prompt) : branch
        var start = base?.trimmingCharacters(in: .whitespaces)
        if start?.isEmpty ?? true { start = await Worktrees.preferredBase(repo: parentPath) }
        let folder = try await Worktrees.create(repo: parentPath, branch: branch, base: start)
        Worktrees.copy(Worktrees.suggestedSetupFiles(repo: parentPath), from: parentPath, to: folder)
        projects.worktrees.add(AgentWorktree(path: folder, branch: branch, base: start, parentPath: parentPath, created: .now))
        logger.info("made a worktree", metadata: ["branch": .string(branch), "path": .string(folder)])
        let tab = try await sessions.start(projectPath: folder, prompt: prompt.isEmpty ? nil : prompt, model: model, effort: effort)
        return (Projects.id(for: folder), tab)
    }

    /// Removes an agent's worktree: its tabs, its folder and its local
    /// branch. Only worktrees lnxbenchd made. After upstream's
    /// `WorktreeCleaner.remove`.
    public func removeAgent(projectID: UUID) async throws {
        guard let worktree = projects.worktree(projectID) else {
            throw Worktrees.Failure(message: "lnxbenchd only removes the worktrees it made for agents.")
        }
        // The folder first: if that fails, nothing else has changed.
        try Worktrees.takeAway(worktree.path)
        for tab in await sessions.tabs(inProject: worktree.path) { _ = await sessions.close(tab) }
        projects.worktrees.remove(path: worktree.path)
        await Worktrees.forget(worktree)
        logger.info("removed a worktree", metadata: ["branch": .string(worktree.branch)])
    }

    /// Watches every tab, connected clients or not, and tells phones when
    /// one needs them or finishes.
    public func followAgents(every interval: Duration = .seconds(1)) async {
        let logger = logger
        await notifier.setLog { logger.info("\($0)") }
        await sessions.setLog { logger.info("\($0)") }
        while !Task.isCancelled {
            let snapshot = await projects.snapshot()
            await notifier.check(snapshot)
            await dashboards.update(snapshot.projects, level: dashboardLevel.withLock { $0 })
            try? await Task.sleep(for: interval)
        }
    }

    public func makeApplication() -> some ApplicationProtocol {
        let router = Router()
        router.get("/healthz") { _, _ in "ok\n" }
        let server = self
        return Application(
            router: router,
            server: .http1WebSocketUpgrade(
                configuration: .init(ws: .init(maxFrameSize: Self.maxMessageSize, autoPing: .enabled(timePeriod: .seconds(30))))
            ) { request, channel, _ in
                guard request.path == "/ws" else { return .dontUpgrade }
                let address = ClientAddress.resolve(
                    peer: channel.remoteAddress?.ipAddress,
                    forwardedFor: request.headerFields[.xForwardedFor],
                    trustedProxies: server.config.trustedProxies)
                return .upgrade([:]) { inbound, outbound, context in
                    let connection = Connection(server: server, address: address, outbound: outbound, logger: context.logger)
                    await connection.run(inbound)
                }
            },
            configuration: .init(address: .hostname(config.listenHost, port: config.listenPort), serverName: nil),
            logger: logger
        )
    }
}

extension HTTPField.Name {
    static let xForwardedFor = HTTPField.Name("X-Forwarded-For")!
}

/// Failed hellos by client address, on every path: five in a minute
/// blocks an address for five minutes.
actor HelloGate {
    private var throttle = HelloThrottle()

    func isBlocked(_ address: String) -> Bool { throttle.isBlocked(address, at: .now) }
    func failed(_ address: String) { throttle.failed(from: address, at: .now) }
}

enum ClientAddress {
    /// The client's address: the peer's, or, when the peer is a trusted
    /// proxy, the last address it added to `X-Forwarded-For`.
    static func resolve(peer: String?, forwardedFor: String?, trustedProxies: [String]) -> String {
        let peer = peer ?? "unknown"
        guard trustedProxies.contains(where: { matches(peer, $0) }), let forwardedFor,
            let last = forwardedFor.split(separator: ",").last?.trimmingCharacters(in: .whitespaces), !last.isEmpty
        else { return peer }
        return last
    }

    /// Whether `address` is `entry`: an exact address, or an IPv4 range
    /// like "10.0.0.0/24".
    static func matches(_ address: String, _ entry: String) -> Bool {
        guard let slash = entry.firstIndex(of: "/") else { return address == entry }
        guard let bits = Int(entry[entry.index(after: slash)...]), (0...32).contains(bits),
            let network = ipv4(String(entry[..<slash])), let value = ipv4(address)
        else { return false }
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - bits)
        return value & mask == network & mask
    }

    static func ipv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let octet = UInt8(part) else { return nil }
            value = value << 8 | UInt32(octet)
        }
        return value
    }
}

/// One client connection, from hello to close.
final actor Connection {
    private let server: Server
    private let address: String
    private let outbound: WebSocketOutboundWriter
    private var logger: Logger
    private let opened = Date.now
    private var lastHeard = Date.now
    private var device: String?
    private var features: Set<String> = []
    private var lastSnapshot: ProjectsSnapshot?
    /// The newer ways of sending things its hello says it reads, out of
    /// the ones lnxbenchd does: icons as a list, and only the projects
    /// that changed. Compressed messages (`deflate`) aren't sent.
    private var accepts: Set<String> = []
    private var lastIcons: [UUID: Data]?
    private var closing = false
    private var lastPlanUsage: PlanUsage?
    /// The automations as this client last had them.
    private var lastAutomations: AutomationList?
    /// The Usage page as last sent, and when it was last looked at.
    private var lastUsage: CompanionUsage?
    private var usageChecked = Date.distantPast
    /// Projects whose Changes panel this client has open, and what it was sent.
    private var watchingChanges: [UUID: ChangesSnapshot?] = [:]
    /// Projects whose files this client has open, and what it was sent.
    private var watchingFiles: [UUID: (listing: FileListing?, revision: Int?)] = [:]
    /// Conversations this client has open.
    private var watching: Set<UUID> = []
    /// Tabs whose terminals this client shows, with the screen it was last
    /// sent of each.
    private var watchingTerminals: [UUID: TerminalScreen?] = [:]
    /// Its previews' tunnel streams, once it opens one.
    private var previews: PreviewTunnels?
    /// The side question last sent for each conversation it watches.
    private var sentSideQuestions: [UUID: SideQuestion] = [:]
    /// Its own, so what's new is new to this client.
    private let transcripts = TranscriptStreamer(
        // Commands and what they print (/rename, /context, ...), as cards; more
        // than upstream sends other devices, but every client draws them.
        options: .init(keepsResults: true, keepsQueue: true, keepsNotices: true, keepsTurnTimes: true, keepsCommands: true))
    /// How much of a conversation goes to a phone at a time, when it
    /// takes pages: about twenty turns with their steps and results.
    /// Upstream's `CompanionServer.pageSize`.
    static let pageSize = 240

    init(server: Server, address: String, outbound: WebSocketOutboundWriter, logger: Logger) {
        self.server = server
        self.address = address
        self.outbound = outbound
        self.logger = logger
        self.logger[metadataKey: "client"] = .string(address)
    }

    nonisolated func run(_ inbound: WebSocketInboundStream) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.tick() }
            group.addTask { await self.followTerminals() }
            do {
                for try await message in inbound.messages(maxSize: Server.maxMessageSize) {
                    let data =
                        switch message {
                        case .text(let text): Data(text.utf8)
                        case .binary(let buffer): Data(buffer.readableBytesView)
                        }
                    guard await self.handle(data) else { break }
                }
            } catch {
                await self.log(.debug, "read failed: \(error)")
            }
            group.cancelAll()
        }
        await finish()
    }

    private func finish() async {
        await previews?.reset()
        previews = nil
        for id in watchingTerminals.keys { await sessions.unwatchTerminal(id) }
        watchingTerminals = [:]
        if let device { logger.info("disconnected", metadata: ["device": .string(device)]) }
    }

    private func log(_ level: Logger.Level, _ message: String) {
        logger.log(level: level, "\(message)")
    }

    // MARK: Messages

    /// Handles one frame. False once the connection should end.
    private func handle(_ data: Data) async -> Bool {
        lastHeard = .now
        guard !closing else { return false }
        guard let message = try? CompanionCoding.decoder.decode(ClientMessage.self, from: data) else {
            await send(.error("Couldn't read that message."))
            return true
        }
        guard let device else {
            // Nothing but hello until a token has checked out.
            guard case .hello(let token, let name, let accepts) = message else { return true }
            return await hello(token: token, name: name, accepts: accepts ?? [])
        }
        switch message {
        case .hello:
            break
        case .ping:
            await send(.pong)
        case .wantIcons(let ids):
            let wanted = Set(ids)
            let icons = await server.projects.icons.icons(for: server.projects.everyFolder())
            await send(.someIcons(icons.filter { wanted.contains($0.key) }))
        case .features(let asked):
            features = Set(asked).intersection(server.offeredFeatures)
            if features.contains(CompanionFeature.automations) { await sendAutomations() }
            if features.contains(CompanionFeature.planUsage) {
                lastPlanUsage = await sessions.planUsage()
                await send(.planUsage(lastPlanUsage))
            }
            if features.contains(CompanionFeature.usage) {
                // What's known now, then the latest once read.
                lastUsage = await server.usage.companionUsage()
                await send(.usage(lastUsage))
                await server.usage.refresh(ifOlderThan: 60)
                usageChecked = .now
                await sendUsage(onlyIfChanged: true)
            }
        case .watchTranscript(let sessionID):
            await watch(sessionID)
        case .unwatchTranscript(let sessionID):
            watching.remove(sessionID)
            await transcripts.forget(except: watching)
        case .earlierTranscript(let sessionID, let before):
            guard watching.contains(sessionID), let path = await sessions.transcriptPath(sessionID) else {
                await send(.earlierTranscript(sessionID: sessionID, messages: [], hasMore: false))
                return true
            }
            let page = await transcripts.earlier(tabID: sessionID, path: path, before: before, count: Self.pageSize)
            await sendTranscript(sessionID, page.messages, earlier: true, hasMore: page.hasMore)
        case .pastSessions(let projectID):
            var past: [PastSessionSummary] = []
            if let project = server.projects.project(projectID) { past = await sessions.pastSessions(projectPath: project.path) }
            await send(.pastSessions(projectID: projectID, sessions: past))
        case .resumeSession(let projectID, let sessionID):
            guard let project = server.projects.project(projectID) else {
                await send(.problem("That project isn't on \(server.config.name) any more."))
                return true
            }
            do {
                let id = try await sessions.resume(projectPath: project.path, sessionID: sessionID)
                server.projects.noteUse(projectID)
                logger.info("resumed a session", metadata: ["session": .string(id.uuidString)])
                await send(.started(projectID: projectID, sessionID: id))
                await sendProjects()
            } catch Sessions.ResumeProblem.notFound {
                await send(
                    .problem("Couldn't find that conversation in \(project.name ?? URL(fileURLWithPath: project.path).lastPathComponent)."))
            } catch {
                logger.error("couldn't resume a session: \(error)")
                await send(.problem("Couldn't start Claude: \(error)"))
            }
        case .newClaudeTab(let projectID, let prompt, let agent):
            // lnxbenchd runs Claude Code only and offers no other agents,
            // so apps send nil; anything else gets a reason, not Claude.
            if let agent, agent != .claude {
                await send(.problem("\(server.config.name) runs Claude Code only, not \(agent.rawValue)."))
                return true
            }
            guard let project = server.projects.project(projectID) else {
                await send(.problem("That project isn't on \(server.config.name) any more."))
                return true
            }
            do {
                let id = try await sessions.start(projectPath: project.path, prompt: prompt)
                server.projects.noteUse(projectID)
                logger.info("started a tab", metadata: ["session": .string(id.uuidString)])
                await send(.started(projectID: projectID, sessionID: id))
                await sendProjects()
            } catch {
                logger.error("couldn't start a tab: \(error)")
                await send(.problem("Couldn't start Claude: \(error)"))
            }
        // `ticket` comes only from apps told about Linear (linearScopes), which lnxbenchd doesn't offer.
        case .newAgent(let parentID, let prompt, let branch, let base, _):
            do {
                let started = try await server.startAgent(parentID: parentID, prompt: prompt, branch: branch, base: base)
                server.projects.noteUse(parentID)
                await send(.started(projectID: started.project, sessionID: started.tab))
                await sendProjects()
            } catch {
                await send(.problem("\(error)"))
            }
        case .removeAgent(let projectID, _):
            do {
                try await server.removeAgent(projectID: projectID)
            } catch {
                await send(.problem("\(error)"))
            }
            await sendProjects()
        case .closeSession(_, let sessionID):
            if await sessions.close(sessionID) {
                logger.info("closed a tab", metadata: ["session": .string(sessionID.uuidString)])
                watching.remove(sessionID)
                await sendProjects()
            }
        case .reply(let sessionID, let text):
            let problem = await sessions.reply(text, to: sessionID)
            await send(.sent(sessionID: sessionID, ok: problem == nil, problem: problem))
        case .replyWithAttachments(let sessionID, let text, let attachments):
            let problem = await sessions.reply(text, images: attachments.map(\.data), to: sessionID)
            await send(.sent(sessionID: sessionID, ok: problem == nil, problem: problem))
        case .answer(let sessionID, let allow):
            let problem = await sessions.answer(allow: allow, in: sessionID)
            await send(.sent(sessionID: sessionID, ok: problem == nil, problem: problem))
            await sendProjects()
        case .answerQuestions(let sessionID, let answers):
            let problem = await sessions.answerQuestions(answers, in: sessionID)
            await send(.sent(sessionID: sessionID, ok: problem == nil, problem: problem))
            await sendProjects()
        case .setPermissionMode(let sessionID, let raw):
            guard let mode = PermissionMode(rawValue: raw) else {
                await send(.sent(sessionID: sessionID, ok: false, problem: "That isn't a mode Claude Code has."))
                return true
            }
            let problem = await sessions.setPermissionMode(mode, in: sessionID)
            await send(.sent(sessionID: sessionID, ok: problem == nil, problem: problem))
            await sendProjects()
        case .slashCommands(let projectID):
            guard let project = server.projects.project(projectID) else { return true }
            let home = server.config.claudeConfigDirectory
            let commands = await Task.detached { SlashCommandLibrary.find(projectPath: project.path, home: home) }.value
            await send(.slashCommands(projectID: projectID, commands: commands))
        case .sendQueueNow(let sessionID):
            let problem = await sessions.sendQueueNow(sessionID)
            await send(.sent(sessionID: sessionID, ok: problem == nil, problem: problem))
            await sendProjects()
        case .takeBackQueue(let sessionID, let queued, let keep):
            let problem = await sessions.takeBackQueue(queued: queued, keep: keep, in: sessionID)
            await send(.sent(sessionID: sessionID, ok: problem == nil, problem: problem))
        case .interrupt(let sessionID):
            let problem = await sessions.interrupt(sessionID)
            await send(.sent(sessionID: sessionID, ok: problem == nil, problem: problem))
            await sendProjects()
        case .watchChanges(let projectID):
            guard let project = server.projects.project(projectID) else { return true }
            let changes = await server.repos.changes(path: project.path, fresh: true)
            watchingChanges[projectID] = changes
            await send(.changes(projectID: projectID, snapshot: changes))
        case .unwatchChanges(let projectID):
            watchingChanges[projectID] = nil
        case .setBaseRef(let projectID, let ref):
            guard let project = server.projects.project(projectID), await server.repos.setBase(ref, path: project.path) else { return true }
            if watchingChanges.keys.contains(projectID) {
                let changes = await server.repos.changes(path: project.path, fresh: true)
                watchingChanges[projectID] = changes
                await send(.changes(projectID: projectID, snapshot: changes))
            }
        case .refreshChanges(let projectID):
            // As the Changes panel's refresh button on the Mac: fetch, then
            // read the repo again. Its own task, since a fetch can take a while.
            guard let project = server.projects.project(projectID) else { return true }
            Task {
                do {
                    _ = try await GitClient(root: URL(fileURLWithPath: project.path)).fetch()
                } catch {
                    await self.send(.problem("Couldn't fetch: \(error)"))
                }
                guard self.watchingChanges.keys.contains(projectID) else { return }
                let changes = await self.server.repos.changes(path: project.path, fresh: true)
                self.watchingChanges[projectID] = changes
                await self.send(.changes(projectID: projectID, snapshot: changes))
            }
        case .diff(let projectID, let change):
            var lines: [DiffLine] = []
            if let project = server.projects.project(projectID) {
                lines = await server.repos.diff(
                    path: project.path, change: change, forReview: features.contains(CompanionFeature.codeReview))
            }
            await send(.diff(projectID: projectID, changeID: change.id, lines: lines))
        case .reviewCommit(let projectID, let hash):
            guard features.contains(CompanionFeature.codeReview), let project = server.projects.project(projectID) else { return true }
            let review = await server.repos.commitReview(path: project.path, hash: hash)
            await send(.commitReview(projectID: projectID, hash: hash, review: review))
        case .image(let imageID):
            var paths: [String] = []
            for id in watching { if let path = await sessions.transcriptPath(id) { paths.append(path) } }
            if let image = await server.previews.full(id: imageID, transcriptPaths: paths) { await send(.image(image)) }
        case .watchFiles(let projectID):
            guard server.projects.project(projectID) != nil, watchingFiles[projectID] == nil else { return true }
            watchingFiles[projectID] = (nil, nil)
            await followRepos(onlyFiles: projectID)
        case .unwatchFiles(let projectID):
            watchingFiles[projectID] = nil
        case .readFile(let projectID, let path):
            var content = FileContent.missing
            if let project = server.projects.project(projectID) { content = await server.repos.read(path, path: project.path) }
            await send(.file(projectID: projectID, path: path, content: content))
            // The colors follow, so the text shows right away. As upstream.
            if features.contains(CompanionFeature.codeReview), case .text(let text) = content,
                let runs = await SyntaxColors.shared.runs(in: text, path: path)
            {
                await send(.fileCode(projectID: projectID, path: path, runs: runs))
            }
        case .readFilePart(let projectID, let path, let offset, let length):
            var part: FilePart?
            if let project = server.projects.project(projectID) {
                part = await server.repos.readPart(path, path: project.path, offset: offset, length: length)
            }
            await send(
                .filePart(
                    projectID: projectID, path: path, offset: offset, length: length, part: part,
                    problem: part == nil ? "It may have been moved or deleted on \(server.config.name)." : nil))
        case .registerPush(let token, let sealed, let service):
            // Only Apple's: Firebase (Android) isn't offered (fcmPush).
            guard service == nil else { return true }
            server.pushDevices.register(token: token, device: device, sealed: sealed == true)
            logger.info(
                "registered for notifications",
                metadata: [
                    "sealed": .stringConvertible(sealed == true),
                    "seal key": .stringConvertible(server.devices.sealKey(for: device) != nil),
                ])
        case .unregisterPush(let token):
            // Only the device's own: one paired phone can't turn off another's.
            server.pushDevices.forget(token: token, device: device)
            logger.info("unregistered from notifications")
        case .watchTerminal(let sessionID):
            guard features.contains(CompanionFeature.terminal), watchingTerminals[sessionID] == nil,
                await sessions.watchTerminal(sessionID)
            else { return true }
            watchingTerminals.updateValue(nil, forKey: sessionID)
            logger.info("showing a terminal", metadata: ["session": .string(sessionID.uuidString)])
            await sendTerminals()
        case .unwatchTerminal(let sessionID):
            guard watchingTerminals.removeValue(forKey: sessionID) != nil else { return true }
            await sessions.unwatchTerminal(sessionID)
        case .terminalInput(let sessionID, let input):
            // Only a terminal it's showing: nobody types into one unseen.
            guard watchingTerminals.keys.contains(sessionID) else { return true }
            await sessions.terminalInput(input, in: sessionID)
            // What the key did, without waiting for the next look.
            try? await Task.sleep(for: .milliseconds(50))
            await sendTerminals()
        case .notificationPrefs(let token, let muted):
            server.pushDevices.setMuted(muted, token: token, device: device)
        case .registerDashboard(let token, let ended):
            guard features.contains(CompanionFeature.dashboard) else { return true }
            await server.dashboards.register(token: token, ended: ended)
            logger.info(ended ? "lock screen dashboard ended" : "lock screen dashboard started")
        // Clients don't ask for these; they look for them in the welcome.
        case .browseFolder(let path):
            guard server.offeredFeatures.contains(CompanionFeature.addProject) else { return true }
            let listing = await Task.detached(priority: .userInitiated) { FolderListing.read(path, home: Paths.home) }.value
            await send(.folder(listing))
        case .addProject(let path):
            guard server.offeredFeatures.contains(CompanionFeature.addProject) else { return true }
            let server = server
            let added = await Task.detached { server.addProject(path: path) }.value
            await send(.projectAdded(path: added.path, projectID: added.projectID, problem: added.problem))
            await sendProjects()
        case .renameProject(let projectID, let name):
            guard server.offeredFeatures.contains(CompanionFeature.projectMenu) else { return true }
            let server = server
            if let problem = await Task.detached(operation: { server.renameProject(projectID, to: name) }).value {
                await send(.problem(problem))
            }
            await sendProjects()
        case .removeProject(let projectID):
            guard server.offeredFeatures.contains(CompanionFeature.projectMenu) else { return true }
            if let problem = await server.removeProject(projectID) { await send(.problem(problem)) }
            await sendProjects()
        case .setProjectIcon(let projectID, let image, let fileExtension):
            guard server.offeredFeatures.contains(CompanionFeature.projectMenu),
                let project = server.projects.configured(projectID)
            else { return true }
            do {
                if let image {
                    try await server.projects.icons.setIcon(data: image, fileExtension: fileExtension, projectPath: project.path)
                } else {
                    try await server.projects.icons.resetIcon(projectPath: project.path)
                }
                logger.info(image == nil ? "icon reset" : "icon set", metadata: ["project": .string(project.path)])
            } catch {
                await send(.problem("Couldn't change the icon: \(error)"))
            }
            await sendIcons()
            await sendProjects()
        case .showHiddenWorktrees(let projectID):
            guard server.offeredFeatures.contains(CompanionFeature.projectMenu),
                let project = server.projects.configured(projectID)
            else { return true }
            server.projects.settings.showHiddenWorktrees(of: project.path)
            server.projects.relist(project.path)
            await sendProjects()
        case .hideExternalWorktree(let projectID):
            guard server.offeredFeatures.contains(CompanionFeature.projectMenu) else { return true }
            await server.hideExternalWorktree(projectID)
            await sendProjects()
        case .setNotifiesPhone(let projectID, let isOn):
            guard server.offeredFeatures.contains(CompanionFeature.projectMenu),
                let project = server.projects.root(of: projectID)
            else { return true }
            server.projects.settings.setNotifiesPhone(project.path, isOn)
            logger.info(isOn ? "phone notifications on" : "phone notifications off", metadata: ["project": .string(project.path)])
            await sendProjects()
        case .setClaudeAccount:
            // Never asked: lnxbenchd lists no accounts, so the menu has none to pick.
            await send(.problem("\(server.config.name) uses one Claude account: the one its user is signed in with."))
        case .writeFile(let projectID, let path, let text):
            guard server.offeredFeatures.contains(CompanionFeature.editFiles) else { return true }
            var problem: String? = "That project isn't on \(server.config.name) any more."
            if let project = server.projects.project(projectID) {
                problem = await server.repos.write(text, to: path, path: project.path)
                logger.info(
                    problem == nil ? "saved a file" : "didn't save a file",
                    metadata: ["project": .string(project.path), "file": .string(path)])
            }
            await send(.fileSaved(projectID: projectID, path: path, problem: problem))
        case .artifacts(let projectID):
            guard let project = server.projects.project(projectID) else { return true }
            let home = sessions.claudeHome
            let local = features.contains(CompanionFeature.artifactPages)
            let links = await Task.detached(priority: .utility) {
                ArtifactLibrary.load(path: project.path, claudeHome: home, includingLocal: local)
            }.value
            await send(.artifacts(projectID: projectID, links: links))
        case .artifactPage(let projectID, let url):
            guard features.contains(CompanionFeature.artifactPages), let project = server.projects.project(projectID) else { return true }
            let name = server.config.name
            let page = await Task.detached(priority: .userInitiated) {
                LocalPages.read(url, inProject: URL(fileURLWithPath: project.path), host: name)
            }.value
            await send(.artifactPage(projectID: projectID, page: page))
        case .tunnel(let frame):
            guard features.contains(CompanionFeature.previews) else { return true }
            if previews == nil {
                let sessions = sessions, name = server.config.name
                previews = PreviewTunnels(
                    send: { [weak self] frame in await self?.send(.tunnel(frame)) },
                    check: { port in
                        await sessions.isServing(port) ? nil : "Port \(port) isn't a server running in a tab on \(name)."
                    })
            }
            await previews?.receive(frame)
        case .day(let daysBack):
            await send(.day(await server.companionDay(daysBack: daysBack)))
        case .askSideQuestion(let sessionID, let id, let question):
            guard features.contains(CompanionFeature.sideQuestions) else { return true }
            if let problem = await sessions.askSideQuestion(question, id: id, in: sessionID) {
                await send(
                    .sideQuestion(
                        sessionID: sessionID, question: SideQuestion(id: id, question: question, state: .failed, problem: problem)))
            } else {
                logger.info("asked a side question", metadata: ["session": .string(sessionID.uuidString)])
                await sendSideQuestions()
            }
        case .dismissSideQuestion(let sessionID, let id):
            guard features.contains(CompanionFeature.sideQuestions) else { return true }
            await sessions.sideQuestions.dismiss(tabID: sessionID, id: id)
            await sendSideQuestions()
        case .splitTasks(let message):
            guard features.contains(CompanionFeature.sendTasks) else { return true }
            let configured = server.projects.projects
            let projects = TaskSplitter.projects(configured)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let paths = Dictionary(configured.map { (Projects.id(for: $0.path), $0.path) }, uniquingKeysWith: { first, _ in first })
            let launch = sessions.claudeLaunch, folder = server.config.stateDirectory.appendingPathComponent("one-shot")
            // Its own task: Claude takes a few seconds, and other requests shouldn't wait.
            Task {
                var result = TaskSplitResult(message: message, tasks: [], projects: projects, existingBranches: [:])
                switch await TaskSplitter.split(message, projects: projects, paths: paths, launch: launch, folder: folder) {
                case .success(let tasks):
                    result.tasks = tasks
                    // Every project's branches, so a task moved to another
                    // project on the phone can be checked there too.
                    for project in projects {
                        if let path = paths[project.id] {
                            result.existingBranches[project.id] = Array(await TaskSplitter.existingBranches(path))
                        }
                    }
                case .failure(let failure):
                    result.problem = failure.message
                }
                await self.send(.taskSplit(result))
            }
        case .startTasks(let tasks):
            guard features.contains(CompanionFeature.sendTasks) else { return true }
            Task {
                var failures: [UUID: String] = [:]
                for task in tasks {
                    guard let projectID = task.projectID, self.server.projects.configured(projectID) != nil else {
                        failures[task.id] = "This project is no longer on \(self.server.config.name)."
                        continue
                    }
                    do {
                        _ = try await self.server.startAgent(
                            parentID: projectID, prompt: task.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                            branch: task.branch.trimmingCharacters(in: .whitespaces), base: nil)
                        self.server.projects.noteUse(projectID)
                    } catch {
                        failures[task.id] = "\(error)"
                    }
                }
                self.logTasks(started: tasks.count - failures.count, of: tasks.count)
                await self.send(.tasksStarted(failures: failures))
                await self.sendProjects()
            }
        case .runShortcut(let projectID, let shortcutID):
            guard let found = server.projects.shortcuts(for: projectID), let shortcut = found.list.first(where: { $0.id == shortcutID })
            else { return true }
            if shortcut.reuses, !(await sessions.shells(running: shortcut.command, in: found.path)).isEmpty { return true }
            do {
                try await sessions.runShell(shortcut.command, in: found.path)
                logger.info("ran a shortcut", metadata: ["project": .string(found.path), "shortcut": .string(shortcut.name)])
            } catch {
                await send(.problem("Couldn't run \(shortcut.name): \(error)"))
            }
            await sendProjects()
        case .stopShortcut(let projectID, let shortcutID):
            guard let found = server.projects.shortcuts(for: projectID), let shortcut = found.list.first(where: { $0.id == shortcutID })
            else { return true }
            await sessions.stopShells(running: shortcut.command, in: found.path)
            logger.info("stopped a shortcut", metadata: ["project": .string(found.path), "shortcut": .string(shortcut.name)])
            await sendProjects()
        case .automations:
            guard features.contains(CompanionFeature.automations) else { return true }
            await sendAutomations()
        case .setAutomationPaused(let id, let paused):
            guard features.contains(CompanionFeature.automations) else { return true }
            await server.automations.setPaused(paused, id: id)
            logger.info("automation \(paused ? "paused" : "resumed")", metadata: ["automation": .string(id.uuidString)])
            await sendAutomations(onlyIfChanged: true)
        case .runAutomation(let id):
            guard features.contains(CompanionFeature.automations) else { return true }
            // Its own task: making a worktree takes a moment.
            Task {
                let run = await self.server.automations.runNow(id)
                if run?.state != .running {
                    await self.send(.problem(run?.note ?? "That automation isn't on \(self.server.config.name) any more."))
                }
                self.logger.info("ran an automation now", metadata: ["automation": .string(id.uuidString)])
                await self.sendAutomations(onlyIfChanged: true)
                await self.sendProjects()
            }
        case .saveAutomation(let automation):
            guard features.contains(CompanionFeature.automations) else { return true }
            if server.projects.project(automation.projectID) == nil {
                await send(.problem("That project isn't on \(server.config.name) any more."))
            } else if let problem = await server.automations.save(automation) {
                await send(.problem(problem))
            } else {
                logger.info("saved an automation", metadata: ["automation": .string(automation.id.uuidString)])
            }
            await sendAutomations(onlyIfChanged: true)
        case .removeAutomation(let id):
            guard features.contains(CompanionFeature.automations) else { return true }
            await server.automations.remove(id)
            logger.info("removed an automation", metadata: ["automation": .string(id.uuidString)])
            await sendAutomations(onlyIfChanged: true)
        case .pinProject(let projectID, let pinned):
            server.projects.pin(projectID, pinned)
            await sendProjects()
        case .setProjectActive(let projectID, let active):
            server.projects.setActive(projectID, active)
            await sendProjects()
        case .reorderProjects(let ids):
            server.projects.reorder(ids)
            await sendProjects()
        case .registerActivity, .registerActivityStart:
            // Read-only or bookkeeping requests for features not offered yet.
            break
        default:
            await send(.problem(Self.notYet))
            logger.info("refused", metadata: ["device": .string(device), "request": .string(Self.name(of: message))])
        }
        return true
    }

    static let notYet = "lnxbenchd can't do that yet."

    /// The automations and their latest runs, to a client with the
    /// automations feature: after `features`, and whenever they change.
    private func sendAutomations(onlyIfChanged: Bool = false) async {
        let list = await server.automations.list
        guard !onlyIfChanged || list != lastAutomations else { return }
        lastAutomations = list
        await send(.automations(list))
    }

    /// The case name only: never the token or a prompt.
    static func name(of message: ClientMessage) -> String {
        String(String(describing: message).prefix { $0 != "(" })
    }

    static let readable: Set<String> = [CompanionFeature.iconList, CompanionFeature.projectChanges]

    private func hello(token: String, name: String, accepts: [String]) async -> Bool {
        // A throttled address only slows wrong tokens down: behind a proxy's
        // routing mesh every client shares one address, so refusing it would
        // lock paired devices out along with whoever guessed. Tokens are
        // 256-bit, so the delay is enough.
        let throttled = await server.gate.isBlocked(address)
        guard let device = server.devices.device(for: token) else {
            await server.gate.failed(address)
            logger.warning(
                "rejected a hello with an unknown token", metadata: ["says": .string(Self.printable(name)), "throttled": "\(throttled)"])
            if throttled { try? await Task.sleep(for: server.throttleDelay) }
            await send(.error(PairingInfo.rejectedMessage))
            // Give the error time to go out before closing.
            try? await Task.sleep(for: .milliseconds(500))
            await close()
            return false
        }
        self.device = device
        self.accepts = Set(accepts).intersection(Self.readable)
        logger[metadataKey: "device"] = .string(device)
        logger.info("connected", metadata: ["says": .string(Self.printable(name))])
        await send(
            .welcome(
                macName: server.config.name, protocolVersion: companionProtocolVersion,
                features: server.offeredFeatures, appVersion: "lnxbenchd \(LnxbenchdVersion.string)"))
        await sendIcons()
        await sendProjects()
        return true
    }

    /// A client-chosen name, safe for one log line.
    static func printable(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(64).map(Character.init))
    }

    // MARK: Terminals

    /// Looks at the terminals this client shows four times a second, as
    /// upstream's `CompanionServer.updateTerminalTimer` does, and at
    /// nothing while it shows none.
    private func followTerminals() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, !closing else { return }
            if !watchingTerminals.isEmpty { await sendTerminals() }
        }
    }

    /// Sends what changed in each terminal this client shows.
    private func sendTerminals() async {
        for (id, last) in watchingTerminals {
            guard let screen = await sessions.terminalScreen(id) else { continue }
            // Stopped showing it while the screen was read.
            guard watchingTerminals[id] != nil, let update = screen.update(since: last) else { continue }
            watchingTerminals.updateValue(screen, forKey: id)
            await send(.terminal(sessionID: id, update: update))
        }
    }

    // MARK: Timers

    private func tick() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: server.tickInterval)
            guard !Task.isCancelled, !closing else { return }
            let now = Date.now
            guard let device else {
                if now.timeIntervalSince(opened) > server.helloTimeout {
                    logger.info("no hello in time, closing")
                    await close()
                    return
                }
                continue
            }
            if !server.devices.isPaired(device) {
                logger.info("device was revoked, closing")
                await send(.error(PairingInfo.rejectedMessage))
                await close()
                return
            }
            if features.contains(CompanionFeature.keepalive), now.timeIntervalSince(lastHeard) > server.silenceTimeout {
                logger.info("silent for too long, closing")
                await close()
                return
            }
            await sendProjects(onlyIfChanged: true)
            await sendIcons(onlyIfChanged: true)
            await followTranscripts()
            await followRepos()
            await sendSideQuestions()
            if features.contains(CompanionFeature.usage), now.timeIntervalSince(usageChecked) > 10 {
                usageChecked = now
                await server.usage.refresh(ifOlderThan: 600)
                await sendUsage(onlyIfChanged: true)
            }
            if features.contains(CompanionFeature.automations) { await sendAutomations(onlyIfChanged: true) }
            if features.contains(CompanionFeature.planUsage) {
                let usage = await sessions.planUsage()
                if usage != lastPlanUsage {
                    lastPlanUsage = usage
                    await send(.planUsage(usage))
                }
            }
        }
    }

    // MARK: Changes and files

    /// Sends what changed in the projects whose Changes or files this
    /// client has open. `Repos` reads each again only every few seconds.
    private func followRepos(onlyFiles: UUID? = nil) async {
        if onlyFiles == nil {
            for (projectID, sent) in watchingChanges {
                guard let project = server.projects.project(projectID) else { continue }
                let changes = await server.repos.changes(path: project.path)
                guard changes != sent, watchingChanges.keys.contains(projectID) else { continue }
                watchingChanges[projectID] = changes
                await send(.changes(projectID: projectID, snapshot: changes))
            }
        }
        for (projectID, sent) in watchingFiles where onlyFiles == nil || onlyFiles == projectID {
            guard let project = server.projects.project(projectID) else { continue }
            let now = await server.repos.files(path: project.path)
            guard watchingFiles[projectID] != nil else { continue }
            if now.listing != sent.listing { await send(.files(projectID: projectID, listing: now.listing)) }
            if now.revision != sent.revision { await send(.fileRevision(projectID: projectID, revision: now.revision)) }
            watchingFiles[projectID] = (now.listing, now.revision)
        }
    }

    // MARK: Sessions

    private var sessions: Sessions { server.sessions }

    /// Opens a conversation: what's there so far, then what's new on
    /// each tick.
    private func watch(_ id: UUID) async {
        watching.insert(id)
        await sessions.markSeen(id)
        guard let path = await sessions.transcriptPath(id) else {
            // Not started yet: an empty conversation rather than a spinner.
            await send(.transcript(sessionID: id, messages: [], replaces: true))
            return
        }
        let opening = await transcripts.opening(tabID: id, path: path)
        await sendTranscript(id, opening.messages, replaces: true, hasMore: opening.hasMore)
    }

    private func followTranscripts() async {
        for id in watching {
            guard let path = await sessions.transcriptPath(id),
                let fresh = await transcripts.poll(tabID: id, path: path)
            else { continue }
            await sessions.markSeen(id)
            await sendTranscript(id, fresh.messages, replaces: fresh.replaces)
        }
    }

    /// Sends part of a conversation as this client can take it: results
    /// and queued messages only if it asked, pictures as previews if it
    /// asked for those, a page at a time if it asked for that. After
    /// upstream's `CompanionServer.sendTranscript`.
    private func sendTranscript(
        _ id: UUID, _ messages: [TranscriptMessage], replaces: Bool = false, earlier: Bool = false,
        hasMore: Bool? = nil
    ) async {
        var fitted = fitted(messages)
        var hasMore = hasMore
        let paging = features.contains(CompanionFeature.paging)
        if replaces {
            if paging {
                if fitted.count > Self.pageSize {
                    fitted = Array(fitted.suffix(Self.pageSize))
                    hasMore = true
                }
            } else if hasMore == true {
                // No pages: a note stands in for what isn't there.
                fitted.insert(TranscriptMessage(id: "opening-note", role: .system, text: "Showing the most recent messages."), at: 0)
            }
        }
        if features.contains(CompanionFeature.imagePreviews) { fitted = await server.previews.shrink(fitted) }
        if earlier {
            await send(.earlierTranscript(sessionID: id, messages: fitted, hasMore: hasMore ?? false))
        } else {
            await send(.transcript(sessionID: id, messages: fitted, replaces: replaces, hasMore: paging ? hasMore : nil))
        }
    }

    /// Transcript messages as this client can take them: results, queued
    /// messages, notices and turn times only if it asked for them. After
    /// upstream's `CompanionServer.Client.fitted`.
    private func fitted(_ messages: [TranscriptMessage]) -> [TranscriptMessage] {
        let results = features.contains(CompanionFeature.results), turnTimes = features.contains(CompanionFeature.turnTimes)
        let queue = features.contains(CompanionFeature.queue), agents = features.contains(CompanionFeature.agents)
        return messages.filter {
            (results || $0.resultOf == nil) && (queue || $0.queue == nil) && (agents || $0.notice == nil) && (turnTimes || $0.worked == nil)
                // Not offered: only Codex's transcripts make these, but none go out unasked.
                && $0.alert == nil
        }
    }

    /// The sidebar icons, as the Mac sends them: on hello and when they change.
    private func logTasks(started: Int, of count: Int) {
        logger.info("started agents for tasks", metadata: ["started": .string("\(started)"), "asked": .string("\(count)")])
    }

    /// Side questions of the conversations this client watches, as they
    /// change: asked, answered a bit more, answered, closed.
    private func sendSideQuestions() async {
        guard features.contains(CompanionFeature.sideQuestions) else { return }
        for id in watching {
            let question = await sessions.sideQuestions.question(in: id)
            guard question != sentSideQuestions[id] else { continue }
            sentSideQuestions[id] = question
            await send(.sideQuestion(sessionID: id, question: question))
        }
        sentSideQuestions = sentSideQuestions.filter { watching.contains($0.key) }
    }

    private func sendUsage(onlyIfChanged: Bool) async {
        let usage = await server.usage.companionUsage()
        guard !onlyIfChanged || usage != lastUsage else { return }
        lastUsage = usage
        await send(.usage(usage))
    }

    private func sendIcons(onlyIfChanged: Bool = false) async {
        let icons = await server.projects.icons.icons(for: server.projects.everyFolder())
        guard !onlyIfChanged || icons != lastIcons else { return }
        lastIcons = icons
        if accepts.contains(CompanionFeature.iconList) {
            // The device asks for the ones it doesn't have (`wantIcons`).
            await send(.iconList(icons.mapValues(IconHash.of)))
        } else {
            await send(.icons(icons))
        }
    }

    private func sendProjects(onlyIfChanged: Bool = false) async {
        let snapshot = await server.projects.snapshot()
        guard !onlyIfChanged || snapshot != lastSnapshot else { return }
        let old = lastSnapshot
        lastSnapshot = snapshot
        // After the first whole list on this connection, only what changed.
        if accepts.contains(CompanionFeature.projectChanges), let old, let update = ProjectsUpdate(from: old, to: snapshot) {
            await send(.projectChanges(update))
        } else {
            await send(.projects(snapshot))
        }
    }

    // MARK: Sending

    private func send(_ message: ServerMessage) async {
        guard let data = try? CompanionCoding.encoder.encode(message) else { return }
        // Binary, as the Mac sends: clients take both.
        try? await outbound.write(.binary(ByteBuffer(bytes: data)))
    }

    private func close() async {
        guard !closing else { return }
        closing = true
        try? await outbound.close(.policyViolation, reason: nil)
    }
}
