import BenchCore
import Foundation

/// The agent tabs: Claude Code running in lnxbenchd's tmux server, one tmux
/// session each, started with upstream's hooks so it reports what it's
/// doing in files under the state folder.
///
/// What's kept, under the state directory:
/// - `tabs.json`: each tab's project, so the sidebar finds them again
///   after a restart (the tmux sessions outlive lnxbenchd)
/// - `claude-sessions/<tab id>.json`: the session Claude Code started,
///   written by the SessionStart hook
/// - `claude-state/<tab id>[.<event>.json]`: what it's doing, written by
///   the other hooks
/// - `claude-hooks.json`: the settings file with those hooks
public actor Sessions {
    public typealias SavedTab = Tab

    public struct Tab: Codable, Sendable, Equatable {
        public var id: UUID
        public var projectPath: String
        public var created: Date
        /// When a client last opened the conversation: a finished turn
        /// after that is news ("done"), one before it isn't.
        var seenAt: Date?
    }

    /// One tab as it is now: tmux's view and the hooks'.
    struct Live: Sendable {
        var tab: Tab
        var title: String
        /// The pane's process: Claude, or the shell starting it.
        var pid: Int32? = nil
        var screen: String?
        var details: AgentDetails?
        var isRunning: Bool
        /// Its subagents, oldest first.
        var agents: [AgentStatus] = []
        /// What its transcript says: context, model, checklist, trail.
        var info: TranscriptInfo?
    }

    nonisolated let tmux: Tmux
    nonisolated let claudeCommand: String
    /// Claude Code's own folder, where past conversations are.
    nonisolated let claudeHome: URL
    nonisolated let sessionsFolder: URL
    nonisolated let stateFolder: URL
    nonisolated let hooksFile: URL
    nonisolated let tabsFile: URL
    /// What Claude Code's status line last passed on: the plan's usage.
    nonisolated let statusFile: URL
    /// Pictures sent with messages.
    nonisolated let pictures: Pictures
    /// When tabs sat on a permission prompt, for the day timeline.
    nonisolated let waitLog: WaitLog
    /// `/btw` side questions, one per tab.
    nonisolated let sideQuestions = SideQuestions()
    let driver = ClaudeTerminalDriver()
    private let reader = StateReader()
    private let agentReader = AgentReader()
    private let usageReader = TranscriptUsageReader()
    private var tabs: [UUID: Tab] = [:]
    private var live: [UUID: Live] = [:]
    private var refreshed = Date.distantPast
    /// When each tab's Claude last started, here: a tab started again
    /// after a kill counts from then.
    private var launched: [UUID: Date] = [:]
    /// How long Claude has to have run for a kill to start it again. One
    /// that ended sooner might only do it again.
    var restartAfter: TimeInterval = 10
    func setRestartAfter(_ seconds: TimeInterval) { restartAfter = seconds }
    /// How long a refresh is good for, so several clients share one.
    var refreshInterval: TimeInterval = 0.5
    /// Pauses between keys, for pickers to redraw.
    var keyPause: Duration = .milliseconds(250)
    /// How long after starting a tab still counts as starting.
    static let startingFor: TimeInterval = 15
    /// Says yes for you when Claude Code asks whether to trust a tab's
    /// project folder (`trust_project_folders`, D-016).
    nonisolated let trustsProjectFolders: Bool
    /// Tabs whose trust question was answered for you, so it's done once.
    private var trusted: Set<UUID> = []
    private var log: (@Sendable (String) -> Void)?

    public init(
        stateDirectory: URL, tmuxSocket: String, claudeCommand: String,
        claudeHome: URL = Config.defaultClaudeConfigDirectory, trustsProjectFolders: Bool = false
    ) {
        tmux = Tmux(socket: tmuxSocket)
        self.trustsProjectFolders = trustsProjectFolders
        self.claudeCommand = claudeCommand
        self.claudeHome = claudeHome
        sessionsFolder = stateDirectory.appendingPathComponent("claude-sessions")
        stateFolder = stateDirectory.appendingPathComponent("claude-state")
        hooksFile = stateDirectory.appendingPathComponent("claude-hooks.json")
        tabsFile = stateDirectory.appendingPathComponent("tabs.json")
        statusFile = stateDirectory.appendingPathComponent("claude-status.json")
        pictures = Pictures(folder: stateDirectory.appendingPathComponent("attached-images"))
        waitLog = WaitLog(stateDirectory: stateDirectory)
        tabs = Dictionary(Self.savedTabs(stateDirectory: stateDirectory).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// The tabs a lnxbenchd last knew of, from its state directory.
    public static func savedTabs(stateDirectory: URL) -> [SavedTab] {
        guard let data = try? Data(contentsOf: stateDirectory.appendingPathComponent("tabs.json")) else { return [] }
        return (try? JSONDecoder().decode([Tab].self, from: data)) ?? []
    }

    // MARK: Reading

    /// Reads tmux and the hooks' files again, unless that was just done.
    /// Tabs whose tmux session has gone (Claude exited) are forgotten,
    /// unless something killed Claude (`killedSession`): then it starts
    /// again in the same tab, resuming its conversation, as upstream's
    /// `TerminalSession.terminalChildExited` does.
    func refresh(force: Bool = false) async {
        guard force || Date.now.timeIntervalSince(refreshed) >= refreshInterval else { return }
        refreshed = .now
        guard let panes = await tmux.panes() else { return }
        let gone = tabs.keys.filter { panes[$0] == nil }
        if !gone.isEmpty {
            var restarted: Set<UUID> = []
            for id in gone {
                let session = killedSession(id)
                // What the hooks said is about the Claude that's gone.
                forgetFiles(of: id)
                if let tab = tabs[id], let session,
                    (try? await launch(id, projectPath: tab.projectPath, prompt: nil, resuming: session)) != nil
                {
                    log?("tab \(id.uuidString.prefix(8)): Claude was killed; started again, resuming its conversation")
                    restarted.insert(id)
                } else {
                    launched[id] = nil
                }
            }
            tabs = tabs.filter { panes[$0.key] != nil || restarted.contains($0.key) }
            save()
        }
        let details = reader.read(folder: stateFolder)
        var fresh: [UUID: Live] = [:]
        var transcripts: Set<String> = []
        for (id, tab) in tabs {
            guard let pane = panes[id] else { continue }
            var tabNow = Live(
                tab: tab, title: pane.title, pid: pane.pid, screen: await tmux.screen(id), details: details[id],
                isRunning: FileManager.default.fileExists(atPath: sessionFile(id).path))
            if let transcript = details[id]?.transcriptPath ?? recordedTranscript(id) {
                tabNow.agents = agentReader.read(transcript: transcript, since: details[id]?.startedAt)
                tabNow.info = usageReader.read(path: transcript)
                transcripts.insert(transcript)
                // Esc in the terminal: no hook runs, only the transcript
                // says so. After upstream's `TerminalSession.noteInterrupt`.
                if let at = tabNow.info?.interruptedAt, let state = tabNow.details?.state, state == .working || state == .waiting,
                    at > (tabNow.details?.promptAt ?? .distantPast), at > (tabNow.details?.stoppedAt ?? .distantPast)
                {
                    tabNow.details?.state = .done
                    setState(.done, of: id)
                }
            }
            fresh[id] = tabNow
        }
        live = fresh
        usageReader.keep(paths: transcripts)
        for (id, tab) in fresh { waitLog.note(tab: id, project: Projects.id(for: tab.tab.projectPath), details: tab.details) }
        trusted.formIntersection(live.keys)
        await sideQuestions.forget(except: Set(live.keys))
        shells = await tmux.shells()
        if Date.now.timeIntervalSince(portsRead) > 3 { scanPorts() }
        if trustsProjectFolders { trustProjectFolders() }
    }

    func setLog(_ log: @escaping @Sendable (String) -> Void) { self.log = log }

    // MARK: Dev servers

    /// Ports listening under each tab (Claude's and shortcuts'), read at
    /// most every few seconds.
    private var ports: [UUID: [Int]] = [:]
    private var portsRead = Date.distantPast
    /// Shortcut tabs, as tmux last listed them.
    private var shells: [UUID: Tmux.Shell] = [:]

    private func scanPorts() {
        ports = DevServers.scan(panes: live.compactMapValues(\.pid).merging(shells.compactMapValues(\.pid)) { a, _ in a })
        portsRead = .now
    }

    /// Asks a `/btw` side question about a tab's conversation (D-018).
    /// Returns why it can't.
    func askSideQuestion(_ question: String, id: UUID, in tabID: UUID) async -> String? {
        guard let tab = live[tabID] else { return "That session has ended." }
        let transcript = transcriptPath(tabID)
        let folder = transcript.flatMap { TranscriptFolder.read(transcript: $0) } ?? tab.tab.projectPath
        return await sideQuestions.ask(
            question, id: id, tabID: tabID, transcript: transcript, folder: folder, model: tab.info?.usage?.model,
            running: Self.activity(tab) == .working ? tab.details?.action : nil, launch: claudeLaunch)
    }

    /// How a one-off `claude` run starts, with its arguments after this:
    /// through the user's shell as a login and interactive one, exactly as
    /// a tab starts Claude. Sign-in is often only there: a token set in
    /// .bashrc (`CLAUDE_CODE_OAUTH_TOKEN`) is unknown to `bash -lc`. What
    /// .bashrc prints comes first on standard output, so readers skip it.
    nonisolated var claudeLaunch: [String] { [Self.userShell, "-lic", "exec \(claudeCommand) \"$@\"", "claude"] }

    /// Reads the ports again now, for tests that can't wait a few seconds.
    func rescanPortsForTests() { scanPorts() }

    // MARK: Shortcut tabs

    /// Starts a shortcut's command in a tab of its own, in a project's
    /// folder, the way a Claude tab's shell starts.
    func runShell(_ command: String, in projectPath: String) async throws {
        let id = UUID()
        try await tmux.startShell(
            id, folder: projectPath, environment: [DevServers.environmentKey: id.uuidString],
            command: [Self.userShell, "-lic", command], shortcut: command)
        shells = await tmux.shells()
        portsRead = .distantPast
    }

    /// The shortcut tabs running a command in a project's folder.
    func shells(running command: String, in projectPath: String) -> [UUID] {
        shells.filter { $0.value.command == command && $0.value.folder == projectPath }.map(\.key)
    }

    /// The ports a project's shortcut tabs running a command listen on.
    func ports(ofShellsRunning command: String, in projectPath: String) -> [Int] {
        Array(Set(shells(running: command, in: projectPath).flatMap { ports[$0] ?? [] })).sorted()
    }

    /// Ends every shortcut tab running a command in a project's folder.
    func stopShells(running command: String, in projectPath: String) async {
        for id in shells(running: command, in: projectPath) { await tmux.killShell(id) }
        shells = await tmux.shells()
    }

    /// A project's servers, each with the tab it runs in, as the app
    /// lists them. After upstream's `PortScanner.servers(for:)`.
    func servers(projectPath: String) -> [CompanionDevServer] {
        let tabs = live.values.filter { $0.tab.projectPath == projectPath }.sorted { $0.tab.created < $1.tab.created }
        var seen: Set<Int> = []
        var result: [CompanionDevServer] = []
        for tab in tabs {
            for port in ports[tab.tab.id] ?? [] where seen.insert(port).inserted {
                result.append(CompanionDevServer(port: port, tabTitle: displayTitle(tab.title)))
            }
        }
        for (id, shell) in shells where shell.folder == projectPath {
            for port in ports[id] ?? [] where seen.insert(port).inserted {
                result.append(CompanionDevServer(port: port, tabTitle: shell.command))
            }
        }
        return result.sorted { $0.port < $1.port }
    }

    /// Whether a port is a server running in one of the tabs: the only
    /// ports a preview may reach (D-017). Looks again if it isn't yet.
    func isServing(_ port: Int) -> Bool {
        if ports.values.contains(where: { $0.contains(port) }) { return true }
        guard Date.now.timeIntervalSince(portsRead) > 1 else { return false }
        scanPorts()
        return ports.values.contains { $0.contains(port) }
    }

    /// Answers Claude Code's trust question with yes, once per tab, and
    /// only when it asks about the folder the tab was started in.
    private func trustProjectFolders() {
        for (id, tab) in live where !trusted.contains(id) {
            guard !tab.isRunning, let screen = tab.screen, let folder = driver.trustFolder(in: screen),
                Self.isSameFolder(folder, tab.tab.projectPath), let prompt = driver.startupPrompt(in: screen)
            else { continue }
            trusted.insert(id)
            Task { await self.trust(id, prompt: prompt) }
        }
    }

    private func trust(_ id: UUID, prompt: StartupPrompt) async {
        let path = live[id]?.tab.projectPath ?? "?"
        // The driver's options are yes first.
        if let problem = await answerStartup([CompanionAnswer(selected: [0])], prompt: prompt, in: id) {
            log?("couldn't trust \(path) for a new tab: \(problem)")
        } else {
            log?("trusted \(path) for a new tab (trust_project_folders)")
        }
    }

    /// The same folder, however it's written: `~`, a trailing slash, symlinks.
    static func isSameFolder(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        func clean(_ path: String) -> String {
            URL(fileURLWithPath: Paths.expand(path)).standardizedFileURL.resolvingSymlinksInPath().path
        }
        return clean(a) == clean(b)
    }

    /// The tabs in a project folder, as the sidebar shows them, oldest first.
    func companionSessions(projectPath: String) -> [CompanionSession] {
        live.values.filter { $0.tab.projectPath == projectPath }
            .sorted { $0.tab.created < $1.tab.created }
            .map(companionSession)
    }

    func companionSession(_ tab: Live) -> CompanionSession {
        let id = tab.tab.id
        let details = tab.details
        let problem = replyProblem(tab)
        let trust = startupPrompt(tab)?.question
        let plan = trust == nil && details?.questions == nil ? planApproval(tab) : nil
        let activity = trust == nil ? Self.activity(tab) : .waiting
        var session = CompanionSession(
            id: id,
            title: displayTitle(tab.title),
            activity: activity,
            prompt: details?.prompt,
            action: details?.action,
            question: trust?.question ?? details?.question,
            isAllowOrDeny: details?.isAllowOrDeny ?? false,
            summary: details?.summary,
            stoppedAt: details?.stoppedAt,
            contextTokens: tab.info?.usage?.contextTokens,
            contextWindow: tab.info?.usage?.window,
            model: Self.model(tab),
            canReply: problem == nil,
            replyProblem: problem,
            since: Self.activeSince(tab, activity: activity),
            checklist: Self.visibleChecklist(tab, activity: activity),
            questions: trust.map { [$0] } ?? plan.map { [$0] } ?? details?.questions,
            isCompacting: details?.isCompacting ?? false,
            agents: tab.agents.isEmpty ? nil : tab.agents,
            trail: (tab.info?.trail.isEmpty ?? true) ? nil : tab.info?.trail,
            note: tab.info?.note,
            noteAt: tab.info?.noteAt,
            promptAt: details?.promptAt,
            effort: tab.info?.effort,
            command: details?.command,
            permissionMode: driver.permissionMode(in: tab.screen)?.rawValue,
            isStarting: isStarting(tab))
        session.closing = details?.closing
        return session
    }

    /// Working, waiting or finished, from the hooks. A turn that finished
    /// after anyone last looked is news ("done"); otherwise it's idle.
    static func activity(_ tab: Live) -> ActivityKind {
        switch tab.details?.state {
        case .waiting: return .waiting
        case .working: return .working
        case .done:
            guard let stopped = tab.details?.stoppedAt else { return .idle }
            return stopped > (tab.tab.seenAt ?? .distantPast) ? .done : .idle
        case nil: return .idle
        }
    }

    /// The model's name, like "Opus 5.5": a switch the hook just reported,
    /// else what the transcript says, else what the session started with.
    /// As upstream's `TerminalManager` picks it.
    static func model(_ tab: Live) -> String? {
        tab.details?.switchedModel.map(ContextUsage.modelName) ?? tab.info?.model ?? tab.details?.startModel.map(ContextUsage.modelName)
    }

    /// The checklist worth showing: one with steps left, or one finished
    /// during the turn under way. From upstream's `visibleChecklist`.
    static func visibleChecklist(_ tab: Live, activity: ActivityKind) -> [ChecklistItem]? {
        guard let checklist = tab.info?.checklist, !checklist.isEmpty else { return nil }
        if checklist.contains(where: { $0.status != .completed }) { return checklist }
        guard activeSince(tab, activity: activity) != nil, let updated = tab.info?.checklistUpdatedAt,
            let prompt = tab.details?.promptAt, updated >= prompt
        else { return nil }
        return checklist
    }

    /// When the current stretch of work or waiting began.
    static func activeSince(_ tab: Live, activity: ActivityKind) -> Date? {
        switch activity {
        case .waiting: return tab.details?.questionAt ?? tab.details?.toolAt
        case .working:
            if let prompt = tab.details?.promptAt, prompt > (tab.details?.stoppedAt ?? .distantPast) { return prompt }
            return nil
        default: return nil
        }
    }

    /// The pane's title without the mark Claude Code puts in front: ✳ when
    /// idle, which iOS draws as a green emoji (upstream's `AgentTitle`), or
    /// a spinner while it works. tmux's own title (the host name) until
    /// Claude Code sets one.
    func displayTitle(_ title: String) -> String {
        var text = AgentTitle.withoutMark(title)
        if let first = text.unicodeScalars.first, driver.isWorkingMark(first) {
            text = String(String.UnicodeScalarView(text.unicodeScalars.dropFirst())).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty, driver.titleIsAgents(text) else { return "Claude" }
        return text
    }

    func isStarting(_ tab: Live) -> Bool {
        !tab.isRunning && startupPrompt(tab) == nil && Date.now.timeIntervalSince(tab.tab.created) < Self.startingFor
    }

    /// A question asked in the terminal before the session starts (trust
    /// this folder?), read off the screen since no hook has run yet. One
    /// the driver doesn't know is still offered, read as a plain picker.
    /// So is a notice Claude Code puts up between turns, in place of its
    /// message box ("Autocompact now defaults to 400k tokens", with
    /// "enter to confirm · esc to close"), as upstream's Linux host does.
    func startupPrompt(_ tab: Live) -> StartupPrompt? {
        guard let screen = tab.screen else { return nil }
        guard tab.isRunning else { return driver.startupPrompt(in: screen) ?? StartupPicker.prompt(in: screen) }
        guard tab.details?.state == .done, driver.messageBox(in: screen) == nil else { return nil }
        return StartupPicker.prompt(in: screen)
    }

    /// Claude Code's plan picker, read off the screen while the hooks say
    /// a plan is waiting.
    func planApproval(_ tab: Live) -> CompanionQuestion? {
        guard tab.details?.state == .waiting, tab.details?.tool == .planApproval else { return nil }
        return driver.planApproval(in: tab.screen)
    }

    /// Why a message can't be typed into a tab now, or nil when it can.
    /// After upstream's `TerminalManager.companionReplyProblem`.
    func replyProblem(_ tab: Live) -> String? {
        if let prompt = startupPrompt(tab) {
            return "Claude Code \(prompt.blocker). Answer that first."
        }
        let inFront = driver.titleIsAgents(tab.title)
        guard tab.isRunning || Self.canTypeWithoutHooks(claudeInFront: inFront, screen: tab.screen, driver: driver) else {
            if isStarting(tab) || inFront {
                return "Claude is starting, or waiting on a question in its terminal. \(attachHint(tab.tab.id))"
            }
            // The tab runs `exec claude`, so while it's there, Claude is
            // still starting or something in the terminal holds it up. The
            // way in stays on show for as long as that lasts.
            return "Claude hasn't started yet. Something in its terminal may be waiting for you. \(attachHint(tab.tab.id))"
        }
        if tab.details?.state == .waiting {
            if tab.details?.isAllowOrDeny == true { return "Claude is asking for permission. Allow or deny it first." }
            if tab.details?.questions != nil || planApproval(tab) != nil { return "Claude is asking you a question. Answer it first." }
            return "Claude is asking you something in its terminal. \(attachHint(tab.tab.id))"
        }
        // One the driver can name, reply closes first (`TerminalPanels`).
        if driver.openPanel(in: tab.screen) == nil, Self.hasPanelOpen(screen: tab.screen, driver: driver) {
            return "A panel (like /usage) is open in Claude Code's terminal, waiting for Esc. \(attachHint(tab.tab.id))"
        }
        return nil
    }

    /// True when one of Claude Code's panels (`/usage`, `/status`, `/help`
    /// and the like) covers its message box: anything typed would go to
    /// the panel. They all end with "Esc to close" (any case).
    static func hasPanelOpen(screen: String?, driver: any AgentTerminalDriver) -> Bool {
        guard let screen, driver.messageBox(in: screen) == nil else { return false }
        let last = screen.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(3)
        // Lowercase from Claude Code 2.1.341 on ("←/→ to switch · esc to close").
        return last.contains { $0.lowercased().hasSuffix("esc to close") }
    }

    /// Why a message that is one of Claude Code's own commands can't be
    /// sent from Workbench: it opens a panel or picker in the terminal,
    /// which no client can see (upstream leaves these out of other
    /// devices' suggestions). Nil for everything else. Uses upstream's
    /// `ChatCommand` and `SlashCommand.builtIn` lists.
    static func terminalOnlyProblem(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/"), !text.contains("\n") else { return nil }
        let parts = text.dropFirst().split(separator: " ", maxSplits: 1).map(String.init)
        guard let name = parts.first?.lowercased(), !name.isEmpty else { return nil }
        let arguments = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        let terminal = "opens a panel in Claude Code's terminal, which Workbench can't show from here"
        if let chat = ChatCommand(name: name, arguments: arguments) {
            switch chat {
            case .prints: return nil
            case .usage: return "/\(name) \(terminal). Your plan's usage is in the usage rings."
            case .resume: return "/resume \(terminal). Pick one from Past Sessions instead."
            case .status, .help, .export: return "/\(name) \(terminal)."
            // The Mac's own, for moving a chat to another kind of agent,
            // and only Claude runs here.
            case .handoff: return "/handoff moves a conversation to another agent, and this host only runs Claude."
            }
        }
        // Pickers when nothing follows the command.
        if ["model", "effort"].contains(name), arguments.isEmpty {
            return
                "/\(name) with nothing after it opens a picker in the terminal. Name one, like /\(name) \(name == "model" ? "sonnet" : "high")."
        }
        if name == "login" {
            return "/login \(terminal). Log in on the host instead: run claude auth login there, in an ssh session."
        }
        if name == "theme" { return "/theme \(terminal)." }
        guard SlashCommand.builtIn.contains(where: { $0.name == name && $0.opensInTerminal }) else { return nil }
        // These two need no terminal when told what to do.
        if ["resume", "export"].contains(name), !arguments.isEmpty { return nil }
        return "/\(name) \(terminal)."
    }

    /// From upstream's `TerminalManager.canTypeWithoutHooks`: Claude with
    /// no hooks can take a message when its message box is on screen and
    /// isn't a numbered choice.
    static func canTypeWithoutHooks(claudeInFront: Bool, screen: String?, driver: any AgentTerminalDriver) -> Bool {
        guard claudeInFront, let box = driver.messageBox(in: screen) else { return false }
        return box.range(of: #"^\d+\.\s"#, options: .regularExpression) == nil
    }

    func attachHint(_ id: UUID) -> String {
        "To answer it there: tmux -L \(tmux.socket) attach -t \(Tmux.name(id))"
    }

    /// What each open tab is doing now, by its transcript, for the day
    /// timeline. After upstream's `DayActivity.live`.
    func liveStates() -> [String: SessionLiveState] {
        var result: [String: SessionLiveState] = [:]
        for (id, tab) in live {
            guard let path = transcriptPath(id) else { continue }
            switch Self.activity(tab) {
            case .working:
                result[path] = .working
            case .waiting:
                let details = tab.details
                result[path] = .waiting(
                    since: details?.questionAt ?? .now, question: details?.plainAction ?? details?.action ?? details?.question)
            default:
                break
            }
        }
        return result
    }

    func transcriptPath(_ id: UUID) -> String? {
        live[id]?.details?.transcriptPath ?? recordedTranscript(id)
    }

    /// The conversation of a tab whose Claude was ended by something
    /// outside it, like a `pkill` that matched too much, to resume. Claude
    /// removes its session record when you quit it, so one still there
    /// means it never got to. Only for a tab seen running here for long
    /// enough (`restartAfter`), with its conversation saved.
    private func killedSession(_ id: UUID) -> String? {
        guard live[id]?.isRunning == true, let tab = tabs[id],
            Date.now.timeIntervalSince(launched[id] ?? tab.created) >= restartAfter,
            let data = try? Data(contentsOf: sessionFile(id)),
            let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let session = info["session_id"] as? String,
            SessionHistory.file(ofSession: session, projectPath: tab.projectPath, claudeHome: claudeHome) != nil
        else { return nil }
        return session
    }

    /// The transcript the SessionStart hook recorded for a tab.
    private func recordedTranscript(_ id: UUID) -> String? {
        guard let data = try? Data(contentsOf: sessionFile(id)),
            let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return info["transcript_path"] as? String
    }

    func has(_ id: UUID) -> Bool { tabs[id] != nil }

    /// One tab as a client sees it, once tmux and the hooks have been read.
    func companionSession(id: UUID) -> CompanionSession? { live[id].map(companionSession) }

    /// The tabs open in a project folder.
    func tabs(inProject path: String) -> [UUID] {
        tabs.values.filter { $0.projectPath == path }.map(\.id)
    }

    func projectPath(of id: UUID) -> String? { tabs[id]?.projectPath }

    /// Someone opened the conversation: a finished turn is no longer news.
    func markSeen(_ id: UUID) {
        guard tabs[id] != nil else { return }
        tabs[id]?.seenAt = .now
        live[id]?.tab.seenAt = .now
        save()
    }

    // MARK: Starting and stopping

    /// The user's login shell, from the password database: bash, zsh and
    /// fish all take `-l -i -c`.
    static var userShell: String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/sh"
    }

    // MARK: Plan usage

    /// The plan's 5-hour and weekly usage, as Claude Code's status lines
    /// last passed it on. Nil before any has. After upstream's
    /// `PlanUsageMonitor`: each session writes its own file (named for its
    /// `claude` process) only when its numbers change, and the one that
    /// changed last has the newest numbers. The one file every session
    /// shared before (tabs started then still write it) only wins with a
    /// later window or more used, since an idle session repeats old ones.
    func planUsage() -> PlanUsage? { Self.planUsage(statusFile: statusFile) }

    static func planUsage(statusFile: URL, now: Date = .now) -> PlanUsage? {
        func limits(in file: URL) -> [PlanLimit] {
            guard let data = try? Data(contentsOf: file),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let limits = json["rate_limits"] as? [String: Any]
            else { return [] }
            return ClaudeHooks.statusLimits(limits)
        }
        func modified(_ file: URL) -> Date? {
            (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        var sessions: [PlanUsage] = []
        let folder = URL(fileURLWithPath: statusFile.path + ".d")
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            // Anything else is a write in progress.
            guard file.lastPathComponent.allSatisfy(\.isNumber), let changed = modified(file) else { continue }
            // A session that ended leaves its file. Past a week and a day
            // no window it could describe is still open.
            if now.timeIntervalSince(changed) > PlanLimit.week + 86400 {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            let found = limits(in: file)
            if !found.isEmpty { sessions.append(PlanUsage(limits: found, updated: changed)) }
        }
        let shared = modified(statusFile).map { PlanUsage(limits: limits(in: statusFile), updated: $0) }
        var settled: [PlanLimit] = []
        var updated: Date?
        let ids = (sessions + [shared].compactMap { $0 }).flatMap { $0.limits.map(\.id) }
        for id in ids where !settled.contains(where: { $0.id == id }) {
            let fromSessions = sessions.compactMap { usage in
                usage.limits.first { $0.id == id }.map { (limit: $0, changed: usage.updated) }
            }
            let others = [shared?.limits.first { $0.id == id }].compactMap { $0 }
            guard let limit = PlanLimit.settled(sessions: fromSessions, others: others) else { continue }
            settled.append(limit)
            if let changed = fromSessions.filter({ $0.limit == limit }).map(\.changed).max() {
                updated = max(updated ?? changed, changed)
            }
        }
        return settled.isEmpty ? nil : PlanUsage(limits: settled, updated: updated ?? shared?.updated ?? now)
    }

    // MARK: Past sessions

    /// Which tab each running Claude session is in, by Claude's session id,
    /// from what the SessionStart hooks recorded.
    func openSessions() -> [String: UUID] {
        var open: [String: UUID] = [:]
        for id in tabs.keys {
            guard let data = try? Data(contentsOf: sessionFile(id)),
                let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let session = info["session_id"] as? String
            else { continue }
            open[session] = id
        }
        return open
    }

    /// A project's past conversations, newest first, with the tab each is
    /// open in.
    func pastSessions(projectPath: String) -> [PastSessionSummary] {
        let open = openSessions()
        return SessionHistory.load(projectPath: projectPath, claudeHome: claudeHome).map { past in
            PastSessionSummary(
                id: past.id, title: past.title, firstPrompt: past.firstPrompt, lastPrompt: past.lastPrompt,
                branch: past.branch, modified: past.modified,
                openTabID: open[past.id].flatMap { tabs[$0]?.projectPath == projectPath ? $0 : nil })
        }
    }

    enum ResumeProblem: Error, Equatable {
        case notFound
    }

    /// Picks a past conversation back up in a new tab, or finds the tab
    /// it's open in already.
    func resume(projectPath: String, sessionID: String) async throws -> UUID {
        if let tab = openSessions()[sessionID], tabs[tab]?.projectPath == projectPath { return tab }
        // Only the project's own conversations.
        guard SessionHistory.file(ofSession: sessionID, projectPath: projectPath, claudeHome: claudeHome) != nil else {
            throw ResumeProblem.notFound
        }
        return try await start(projectPath: projectPath, prompt: nil, resuming: sessionID)
    }

    /// Starts Claude Code in a new tab in `projectPath`, with `prompt` as
    /// its first message, or picking up the conversation `resuming`.
    /// `model` (as Claude Code's `--model` takes it) and `effort` start it
    /// on those, as an automation's run does; nil leaves each to Claude.
    func start(
        projectPath: String, prompt: String?, resuming: String? = nil, model: String? = nil, effort: EffortLevel? = nil
    ) async throws -> UUID {
        let id = UUID()
        try await launch(id, projectPath: projectPath, prompt: prompt, resuming: resuming, model: model, effort: effort)
        tabs[id] = Tab(id: id, projectPath: projectPath, created: .now)
        save()
        await refresh(force: true)
        return id
    }

    /// Starts Claude Code in tab `id`'s tmux session.
    private func launch(
        _ id: UUID, projectPath: String, prompt: String?, resuming: String?, model: String? = nil, effort: EffortLevel? = nil
    ) async throws {
        try StateDirectory.prepare(sessionsFolder)
        try StateDirectory.prepare(stateFolder)
        let userStatusLine = ClaudeHooks.userStatusLine(in: projectPath, home: claudeHome)
        try writeHooks(userStatusLine: userStatusLine)
        var environment = [
            // Programs started in the tab inherit it, so its servers are found (`DevServers`).
            DevServers.environmentKey: id.uuidString,
            "BENCH_SESSION_FILE": sessionFile(id).path,
            "BENCH_STATE_FILE": stateFolder.appendingPathComponent(id.uuidString).path,
            "BENCH_STATUS_FILE": statusFile.path,
        ]
        if let own = userStatusLine?["command"] as? String, !own.isEmpty { environment["BENCH_USER_STATUS_LINE"] = own }
        var command = "exec \(claudeCommand) --settings \(shellQuote(hooksFile.path))"
        // As upstream's `ClaudeProvider`: after the command's own flags, so these win.
        if let model { command += " --model \(shellQuote(model))" }
        if let effort { command += " --effort \(effort.rawValue)" }
        if let resuming {
            command += " --resume \(shellQuote(resuming))"
        } else if let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            // Through the environment, not typed: see upstream's `AgentLaunch.Start.prompt`.
            environment["BENCH_PROMPT"] = prompt
            command += #" "$BENCH_PROMPT""#
        }
        // The user's own shell, as a login and interactive one, the way a
        // terminal tab starts it: PATH, settings and tokens are often set
        // only in the interactive part (.bashrc). (What Claude Code sets for
        // its own children is kept out: see `Tmux.agentEnvironment`.)
        try await tmux.start(id, folder: projectPath, environment: environment, command: [Self.userShell, "-lic", command])
        launched[id] = .now
    }

    /// Ends a tab: Claude Code and its tmux session.
    func close(_ id: UUID) async -> Bool {
        guard tabs[id] != nil else { return false }
        // Let go of it first, so a refresh while it's killed doesn't take
        // it for killed from outside and start it again.
        tabs[id] = nil
        live[id] = nil
        launched[id] = nil
        await tmux.kill(id)
        forgetFiles(of: id)
        save()
        return true
    }

    private func writeHooks(userStatusLine: [String: Any]?) throws {
        let data = try JSONSerialization.data(
            withJSONObject: ClaudeHooks.settings(userStatusLine: userStatusLine),
            options: [.prettyPrinted, .sortedKeys])
        if (try? Data(contentsOf: hooksFile)) != data { try data.write(to: hooksFile, options: .atomic) }
    }

    private func sessionFile(_ id: UUID) -> URL {
        sessionsFolder.appendingPathComponent("\(id.uuidString).json")
    }

    private func forgetFiles(of id: UUID) {
        try? FileManager.default.removeItem(at: sessionFile(id))
        let files = (try? FileManager.default.contentsOfDirectory(at: stateFolder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(id.uuidString) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func save() {
        let list = tabs.values.sorted { $0.created < $1.created }
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: tabsFile, options: .atomic)
    }

    // MARK: Acting

    /// Types a message into the tab and sends it, or says why it can't.
    /// Pictures go in first as file paths, as dropping files on a terminal
    /// would, and Claude Code shows each as "[Image #n]". After upstream's
    /// `TerminalManager.companionReply`.
    func reply(_ text: String, images: [Data] = [], to id: UUID) async -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty else { return "Nothing to send." }
        await refresh(force: true)
        guard var tab = live[id] else { return "That session has ended." }
        if images.isEmpty, let problem = Self.terminalOnlyProblem(text) { return problem }
        // A panel over the message box (Claude Code's settings, /mcp) would
        // take the message instead of Claude: closed first, as upstream's
        // `TerminalManager.remoteReply` does.
        let panels = panels(id, asking: tab.details?.state == .waiting)
        if driver.openPanel(in: tab.screen) != nil {
            if let problem = await panels.makeWay(agent: "Claude Code") { return problem }
            await refresh(force: true)
            guard let after = live[id] else { return "That session has ended." }
            tab = after
        }
        if let problem = replyProblem(tab) { return problem }
        let files = await pictures.save(images)
        if !images.isEmpty, files.isEmpty {
            return "Couldn't read \(images.count == 1 ? "that picture" : "those pictures"). PNG, JPEG, GIF and WebP work."
        }
        if let paths = TerminalDrop.text(forPaths: files.map(\.path)) {
            guard await tmux.paste(paths + " ", in: id) else { return "Couldn't type into the terminal." }
            // Time for Claude Code to read the files in before the words
            // and Return follow.
            try? await Task.sleep(for: .milliseconds(400 + 150 * files.count))
        }
        if !text.isEmpty {
            guard await tmux.paste(driver.typed(text), in: id) else { return "Couldn't type into the terminal." }
        }
        // Return has to reach the message box after the paste lands.
        try? await Task.sleep(for: .milliseconds(files.isEmpty ? driver.returnDelay : max(250, driver.returnDelay)))
        guard await tmux.press([.returnKey], in: id) else { return "Couldn't type into the terminal." }
        // A command that opens a panel only the terminal shows is closed
        // again and explained.
        guard images.isEmpty, let command = SlashCommand.name(inMessage: text) else { return nil }
        return await panels.problem(after: command)
    }

    /// Reads and closes the panels Claude Code opens over its message box.
    func panels(_ id: UUID, asking: Bool) -> TerminalPanels {
        TerminalPanels(
            driver: driver, screen: { [tmux] in await tmux.screen(id) }, isAsking: { asking },
            press: { [tmux] key in _ = await tmux.press([key], in: id) })
    }

    // MARK: The terminal, from another device

    /// How many clients are showing each tab's terminal.
    private var terminalWatchers: [UUID: Int] = [:]

    /// What a tab's terminal shows, for a client showing it too. Nil for
    /// one that isn't a tab here.
    func terminalScreen(_ id: UUID) async -> TerminalScreen? {
        guard tabs[id] != nil else { return nil }
        return await tmux.terminalScreen(id)
    }

    func terminalInput(_ input: TerminalInput, in id: UUID) async {
        guard tabs[id] != nil else { return }
        await tmux.terminalInput(input, in: id)
    }

    /// A client started showing a tab's terminal. False for no such tab.
    func watchTerminal(_ id: UUID) -> Bool {
        guard tabs[id] != nil else { return false }
        terminalWatchers[id, default: 0] += 1
        return true
    }

    /// A client stopped showing it. Once nobody is, it's put back at its
    /// latest output, in case it was scrolled back: Claude's message box is
    /// read off the screen.
    func unwatchTerminal(_ id: UUID) async {
        guard let count = terminalWatchers[id] else { return }
        if count > 1 {
            terminalWatchers[id] = count - 1
            return
        }
        terminalWatchers[id] = nil
        if tabs[id] != nil { await tmux.leaveScrollback(id) }
    }

    // MARK: Queued messages

    /// Sends Claude's queued messages right away instead of after the step
    /// it's on, as Ctrl+Return does in its terminal. From upstream's
    /// `TerminalManager.sendQueueNow`.
    func sendQueueNow(_ id: UUID) async -> String? {
        await refresh(force: true)
        guard let tab = live[id] else { return "That session has ended." }
        guard let key = driver.sendQueueNowKey else { return "Queued messages can't be sent early here." }
        guard tab.details?.state == .working else { return "Claude already read those messages." }
        return await tmux.press([key], in: id) ? nil : "Couldn't type into the terminal."
    }

    /// Takes every queued message back out of Claude Code, the way pressing
    /// Up in its empty message box does, clears the box, and queues the
    /// ones in `keep` again. Each step checks the screen, so nothing is
    /// deleted that isn't the queue. From upstream's
    /// `TerminalManager.takeBackQueue`.
    func takeBackQueue(queued: [String], keep: [String], in id: UUID) async -> String? {
        await refresh(force: true)
        guard let tab = live[id] else { return "That session has ended." }
        guard driver.takesBackQueue else { return "Queued messages can't be changed here." }
        guard tab.details?.state == .working, !queued.isEmpty else { return "Claude already read those messages." }
        guard let box = driver.messageBox(in: tab.screen) else {
            return "Couldn't find Claude's message box. \(attachHint(id))"
        }
        guard box.isEmpty || driver.isQueueHint(box) else {
            return "There's text in Claude's message box in the terminal. Clear it first. \(attachHint(id))"
        }
        guard await tmux.press([.upArrow], in: id) else { return "Couldn't type into the terminal." }
        try? await Task.sleep(for: .milliseconds(400))
        let taken = driver.messageBox(in: await tmux.screen(id)) ?? ""
        let first = queued[0].split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        let expected = Self.squeezed(taken).hasPrefix(Self.squeezed(String(first.prefix(40))))
        guard !taken.isEmpty, !driver.isHint(taken) else {
            // Up did something else. Down puts it back.
            _ = await tmux.press([.downArrow], in: id)
            return "Couldn't take the queue back. \(attachHint(id))"
        }
        // Clear the box. Too many deletes do nothing once it's empty.
        let count = max(taken.count, queued.joined(separator: "\n").count) + 8
        for start in stride(from: 0, to: count, by: 40) {
            _ = await tmux.press(Array(repeating: .backspace, count: min(40, count - start)), in: id)
            try? await Task.sleep(for: .milliseconds(15))
        }
        try? await Task.sleep(for: .milliseconds(300))
        if let left = driver.messageBox(in: await tmux.screen(id)), !left.isEmpty, !driver.isHint(left) {
            return "Claude's message box didn't clear. \(attachHint(id))"
        }
        // The turn ended first and Up brought back an older message
        // instead: the queue was already read, so don't send it twice.
        guard expected else { return "Claude already read those messages." }
        for text in keep where !text.isEmpty {
            _ = await tmux.paste(driver.typed(text), in: id)
            try? await Task.sleep(for: .milliseconds(driver.returnDelay))
            _ = await tmux.press([.returnKey], in: id)
            try? await Task.sleep(for: .milliseconds(400))
        }
        return nil
    }

    /// Text without any spacing, to compare what's on screen (which wraps)
    /// with what was sent.
    static func squeezed(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }

    /// Steps Claude Code to a permission mode with Shift-Tab, reading its
    /// mode line after each press, as upstream's
    /// `TerminalManager.setPermissionMode` does.
    func setPermissionMode(_ target: PermissionMode, in id: UUID) async -> String? {
        await refresh(force: true)
        guard let tab = live[id] else { return "That session has ended." }
        guard let key = driver.nextModeKey, let start = driver.permissionMode(in: tab.screen) else {
            return "Couldn't find Claude Code's mode in its terminal. \(attachHint(id))"
        }
        if start == target { return nil }
        guard tab.details?.state != .waiting, startupPrompt(tab) == nil else { return "Claude is asking you something. Answer it first." }
        var current = start
        // Bypass, auto, and the usual three: no cycle is longer than 6.
        for _ in 0..<7 {
            guard await tmux.press([key], in: id) else { return "Couldn't type into the terminal." }
            var next: PermissionMode?
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                next = driver.permissionMode(in: await tmux.screen(id))
                if let next, next != current { break }
            }
            guard let next, next != current else { return "Claude Code didn't change its mode. \(attachHint(id))" }
            current = next
            if current == target { return nil }
            if current == start {
                return target == .bypass
                    ? "Bypass permissions is only available when Claude starts with it, like claude --dangerously-skip-permissions."
                    : "\(target.name) isn't available in this Claude session."
            }
        }
        return "Couldn't switch to \(target.name). \(attachHint(id))"
    }

    /// Allows or denies the tool Claude is asking about.
    func answer(allow: Bool, in id: UUID) async -> String? {
        await refresh(force: true)
        guard let tab = live[id], tab.details?.isAllowOrDeny == true else { return "Claude isn't asking for permission right now." }
        // The hook says it's asking a moment before the picker is drawn,
        // and a key pressed before then is lost.
        _ = await waitForPicker(id)
        // Some confirmations aren't numbered and start on No, like the
        // Artifact tool's "Permanently delete …?" (❯ No / Yes): Return
        // there says no. Move to Yes and see that it's there first.
        if allow, let steps = Self.stepsToYes(in: await tmux.screen(id)), steps != 0 {
            let key: AgentKey = steps > 0 ? .downArrow : .upArrow
            guard await tmux.press(Array(repeating: key, count: abs(steps)), in: id) else { return "Couldn't type into the terminal." }
            var onYes = false
            for _ in 0..<10 where !onYes {
                try? await Task.sleep(for: .milliseconds(100))
                onYes = Self.stepsToYes(in: await tmux.screen(id)) == 0
            }
            guard onYes else { return "Couldn't move to Yes in Claude Code's picker. \(attachHint(id))" }
        }
        // Marked first: what the agent's hooks write after the key wins.
        markAnswered(id, continuing: allow)
        guard await tmux.press([allow ? driver.allowKey : driver.denyKey], in: id) else { return "Couldn't type into the terminal." }
        return nil
    }

    /// Waits up to `timeout` for a picker: a numbered choice with the
    /// cursor on it ("❯ 1. Yes"), or a plain Yes/No one. False if none
    /// showed up.
    private func waitForPicker(_ id: UUID, timeout: Duration = .seconds(3)) async -> Bool {
        let clock = ContinuousClock(), deadline = clock.now + timeout
        while clock.now < deadline {
            let screen = await tmux.screen(id)
            let lines = (screen ?? "").components(separatedBy: "\n")
            if lines.contains(where: { $0.range(of: #"[❯›]\s*\d+\.\s"#, options: .regularExpression) != nil }) { return true }
            if Self.stepsToYes(in: screen) != nil { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// In an unnumbered Yes/No picker, how far "Yes" is from the cursor:
    /// Downs if positive, Ups if negative, 0 when the cursor is on it. Nil
    /// for a numbered picker (its first choice is Yes), or none.
    static func stepsToYes(in screen: String?) -> Int? {
        guard let screen else { return nil }
        let lines = screen.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func label(_ line: String) -> String {
            line.hasPrefix("❯") ? String(line.dropFirst()).trimmingCharacters(in: .whitespaces) : line
        }
        // The picker's cursor: the last ❯ line with words (an empty one is the message box).
        guard let cursor = lines.lastIndex(where: { $0.hasPrefix("❯") && !label($0).isEmpty }),
            label(lines[cursor]).range(of: #"^\d+\."#, options: .regularExpression) == nil
        else { return nil }
        let near = max(0, cursor - 4)...min(lines.count - 1, cursor + 4)
        let options = near.filter { label(lines[$0]) == "Yes" || label(lines[$0]) == "No" }
        guard options.contains(cursor), let yes = options.first(where: { label(lines[$0]) == "Yes" }) else { return nil }
        return yes - cursor
    }

    /// Stops what Claude is doing, as Escape does.
    func interrupt(_ id: UUID) async -> String? {
        await refresh(force: true)
        guard let tab = live[id], tab.details?.state == .working else { return "Claude isn't working on anything right now." }
        guard await tmux.press([driver.interruptKey], in: id) else { return "Couldn't type into the terminal." }
        // No hook runs when Claude Code is interrupted, so the turn is
        // over as far as lnxbenchd can tell, until the hooks say otherwise.
        setState(.done, of: id)
        return nil
    }

    /// Answers a picker: the trust question, a plan approval, or Claude's
    /// own questions. After upstream's `TerminalManager.answerQuestions`.
    func answerQuestions(_ answers: [CompanionAnswer], in id: UUID) async -> String? {
        await refresh(force: true)
        guard let tab = live[id] else { return "That session has ended." }
        if let prompt = startupPrompt(tab) { return await answerStartup(answers, prompt: prompt, in: id) }
        if let plan = planApproval(tab) { return await answerPlan(answers, plan: plan, in: id) }
        guard let questions = tab.details?.questions else { return "Claude isn't asking a question right now." }
        let steps: [AnswerStep]
        switch driver.answerSteps(questions: questions, answers: answers) {
        case .success(let found): steps = found
        case .failure(let problem): return problem.message
        }
        markAnswered(id, continuing: true)
        for step in steps {
            switch step {
            case .key(let key): _ = await tmux.press([key], in: id)
            case .text(let text): _ = await tmux.paste(text, in: id)
            }
            try? await Task.sleep(for: keyPause)
        }
        return nil
    }

    private func answerStartup(_ answers: [CompanionAnswer], prompt: StartupPrompt, in id: UUID) async -> String? {
        guard answers.count == 1, let choice = answers[0].selected.first, answers[0].selected.count == 1,
            answers[0].other == nil, prompt.answers.indices.contains(choice)
        else { return "Pick one of the choices." }
        let answer = prompt.answers[choice]
        if let picked = answer.picked, !answer.moves.isEmpty {
            // Moves sent while the agent is still drawing the question are
            // lost, so they go again until the cursor is on the option.
            var there = false
            for _ in 0..<4 {
                for key in answer.moves {
                    _ = await tmux.press([key], in: id)
                    try? await Task.sleep(for: keyPause)
                }
                if StartupPrompt.cursorIsOn(picked, in: await tmux.screen(id)) { there = true; break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard there else { return "Couldn't pick that choice in the terminal. \(attachHint(id))" }
        }
        _ = await tmux.press([answer.confirm], in: id)
        return nil
    }

    private func answerPlan(_ answers: [CompanionAnswer], plan: CompanionQuestion, in id: UUID) async -> String? {
        guard answers.count == 1 else { return "Pick one choice for the plan." }
        let answer = answers[0]
        if let other = answer.other?.trimmingCharacters(in: .whitespacesAndNewlines), !other.isEmpty {
            guard plan.allowsOther == true else { return "Pick one of the choices for the plan." }
            markAnswered(id, continuing: true)
            _ = await tmux.press([.digit(plan.options.count + 1)], in: id)
            try? await Task.sleep(for: keyPause)
            _ = await tmux.paste(other, in: id)
            try? await Task.sleep(for: keyPause)
            _ = await tmux.press([.returnKey], in: id)
            return nil
        }
        guard answer.selected.count == 1, let choice = answer.selected.first, plan.options.indices.contains(choice) else {
            return "Pick one choice for the plan."
        }
        markAnswered(id, continuing: true)
        _ = await tmux.press([.digit(choice + 1)], in: id)
        return nil
    }

    /// Shows the answer right away, before the hooks catch up: as the
    /// state hook would, so the next read agrees.
    private func markAnswered(_ id: UUID, continuing: Bool) {
        guard live[id]?.details?.state == .waiting else { return }
        setState(continuing ? .working : .done, of: id)
    }

    /// Writes a tab's state as its hooks would, so the next read agrees.
    private func setState(_ state: AgentState, of id: UUID) {
        live[id]?.details?.state = state
        let file = stateFolder.appendingPathComponent(id.uuidString)
        try? Data(state.rawValue.utf8).write(to: file, options: .atomic)
    }
}
