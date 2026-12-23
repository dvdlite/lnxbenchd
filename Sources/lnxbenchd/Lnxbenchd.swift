import ArgumentParser
import BenchCore
import BenchServer
import Foundation
import Logging

@main
struct Lnxbenchd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "lnxbenchd",
        abstract: "A Workbench companion server for Linux.",
        version: LnxbenchdVersion.string,
        subcommands: [
            Serve.self, Pair.self, Devices.self, Revoke.self, ProjectCommand.self, NotifyTest.self, DashboardCommand.self,
            DoctorCommand.self,
        ],
        defaultSubcommand: Serve.self
    )
}

struct ConfigOption: ParsableArguments {
    @Option(name: .shortAndLong, help: "Path to config.toml.")
    var config: String = Config.defaultPath

    func load() throws -> Config {
        do {
            return try Config.load(path: config)
        } catch {
            throw ValidationError("\(error)")
        }
    }
}

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run the server.")

    @OptionGroup var options: ConfigOption
    @Flag(help: "Log debug messages.") var verbose = false

    func run() async throws {
        let config = try options.load()
        LoggingSystem.bootstrap { StreamLogHandler.standardError(label: $0) }
        var logger = Logger(label: "lnxbenchd")
        logger.logLevel = verbose ? .debug : .info
        let server = Server(config: config, logger: logger, configPath: options.config)
        let paired = try server.devices.list().count
        logger.info(
            "lnxbenchd \(LnxbenchdVersion.string) listening on \(config.listenHost):\(config.listenPort)",
            metadata: ["projects": .stringConvertible(config.projects.count), "devices": .stringConvertible(paired)])
        if paired == 0 { logger.warning("no devices paired yet; run `lnxbenchd pair --device <name>`") }
        let path = options.config
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.makeApplication().runService() }
            group.addTask { await server.followConfig(at: path) }
            group.addTask { await server.followAgents() }
            group.addTask { await server.followAutomations() }
            // The server ending (a signal) ends the watch too.
            try await group.next()
            group.cancelAll()
        }
    }
}

struct Pair: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Pair a device: makes its token and prints the pairing link.",
        discussion: """
            The link holds the device's token. Anyone with it can run agents as this user, so treat it \
            like an SSH key: paste it into Workbench and don't keep it anywhere else. It can't be shown \
            again; pair again with --replace for a new one.
            """
    )

    @OptionGroup var options: ConfigOption
    @Option(help: "A name for the device, like \"mac-studio\" or \"iphone\".") var device: String
    @Flag(help: "Give an already paired device a new token.") var replace = false
    @Flag(help: "Also draw the link as a QR code, for the iPhone app to scan.") var qr = false

    func run() throws {
        let config = try options.load()
        guard let host = config.publicHost else {
            throw ValidationError("Set public_host in \(options.config): the name clients reach this server at.")
        }
        let token = try DeviceStore(stateDirectory: config.stateDirectory).pair(device: device, replacing: replace, sealHost: host)
        guard let url = PairingInfo(host: host, token: token).url else { throw ValidationError("Couldn't make a link for \(host).") }
        if qr { print(try TerminalQR.render(url.absoluteString) + "\n") }
        print(url.absoluteString)
    }
}

struct Devices: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List the paired devices.")

    @OptionGroup var options: ConfigOption

    func run() throws {
        let config = try options.load()
        let devices = try DeviceStore(stateDirectory: config.stateDirectory).list()
        if devices.isEmpty { print("No devices paired.") }
        let formatter = ISO8601DateFormatter()
        for device in devices { print("\(device.name)\tpaired \(formatter.string(from: device.created))") }
    }
}

struct Revoke: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Unpair a device. Its connections are dropped within seconds.")

    @OptionGroup var options: ConfigOption
    @Argument(help: "The device's name, as `lnxbenchd devices` lists it.") var device: String

    func run() throws {
        let config = try options.load()
        try DeviceStore(stateDirectory: config.stateDirectory).revoke(device: device)
        print("Revoked \(device).")
    }
}

struct ProjectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "project",
        abstract: "List, add and remove the projects Workbench sees.",
        discussion: "Changes go into config.toml; a running lnxbenchd picks them up within seconds.",
        subcommands: [List.self, Add.self, Remove.self],
        defaultSubcommand: List.self
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List the projects.")
        @OptionGroup var options: ConfigOption

        func run() throws {
            let config = try options.load()
            if config.projects.isEmpty { print("No projects. Add one with `lnxbenchd project add <folder>`.") }
            for project in config.projects {
                print(project.name.map { "\(project.path)\t\($0)" } ?? project.path)
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add a folder as a project.")
        @OptionGroup var options: ConfigOption
        @Argument(help: "The folder.") var folder: String
        @Option(help: "The name shown in Workbench. Defaults to the folder's name.") var name: String?

        func run() throws {
            let text = (try? String(contentsOfFile: options.config, encoding: .utf8)) ?? ""
            do {
                let result = try ConfigEditing.adding(path: folder, name: name, to: text)
                try ConfigEditing.save(result.text, to: options.config)
                print("Added \(result.path).")
            } catch let problem as ConfigEditing.Problem {
                throw ValidationError(problem.description)
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a project. Its folder is left alone.",
            discussion: "Agent tabs open in it keep running, but Workbench no longer shows them."
        )
        @OptionGroup var options: ConfigOption
        @Argument(help: "The project's folder, or its name.") var project: String

        func run() throws {
            let config = try options.load()
            let text = try String(contentsOfFile: options.config, encoding: .utf8)
            do {
                let result = try ConfigEditing.removing(project, from: text)
                try ConfigEditing.save(result.text, to: options.config)
                print("Removed \(result.path).")
                let open = Sessions.savedTabs(stateDirectory: config.stateDirectory).filter { $0.projectPath == result.path }.count
                if open > 0 {
                    print(
                        "\(open) agent tab\(open == 1 ? " is" : "s are") still running there; Workbench no longer shows "
                            + "\(open == 1 ? "it" : "them"). See them with: tmux -L \(config.tmuxSocket) ls")
                }
            } catch let problem as ConfigEditing.Problem {
                throw ValidationError(problem.description)
            }
        }
    }
}

struct NotifyTest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "notify-test",
        abstract: "Send a test notification to every phone that turned notifications on."
    )

    @OptionGroup var options: ConfigOption

    func run() async throws {
        let config = try options.load()
        guard let relay = config.pushRelay else { throw ValidationError("Notifications are off (push_relay in \(options.config)).") }
        guard let host = config.publicHost else { throw ValidationError("Set public_host in \(options.config).") }
        let phones = PushDevices(stateDirectory: config.stateDirectory)
        guard !phones.all.isEmpty else {
            throw ValidationError("No phone has turned notifications on. Turn them on in the Workbench app's settings.")
        }
        let notifier = Notifier(
            devices: phones, pairedDevices: DeviceStore(stateDirectory: config.stateDirectory),
            relay: PushRelay(url: relay), host: host)
        await notifier.setLog { print($0) }
        await notifier.notify(title: "Workbench", body: "Notifications are working.", kind: nil, project: nil, session: nil)
        let sent = await notifier.sentCount
        print(sent == 0 ? "Nothing was sent." : "Sent to \(sent) phone\(sent == 1 ? "" : "s").")
    }
}

struct DashboardCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dashboard",
        abstract: "Show or set how much the iPhone's lock screen dashboard shows.",
        discussion: """
            off: no dashboard. counts: project names and working / needs you / finished. full: what each \
            session is doing or said last, as from a Mac. Dashboard updates can't be sealed, so what it \
            shows passes through Workbench's relay and Apple in the clear. A running lnxbenchd follows the \
            change within seconds; a phone offered no dashboard before needs to reconnect.
            """
    )

    @OptionGroup var options: ConfigOption
    @Argument(help: "off, counts or full. Leave out to show the current level.") var level: String?

    func run() throws {
        let config = try options.load()
        guard let level else {
            print(config.dashboard.rawValue)
            return
        }
        guard let chosen = DashboardLevel(rawValue: level) else { throw ValidationError("The level is off, counts or full.") }
        let text = (try? String(contentsOfFile: options.config, encoding: .utf8)) ?? ""
        try ConfigEditing.save(try ConfigEditing.setting("dashboard", to: chosen.rawValue, in: text), to: options.config)
        print("Lock screen dashboard: \(chosen.rawValue).")
    }
}

struct DoctorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "doctor", abstract: "Check this host has what lnxbenchd needs.")

    @OptionGroup var options: ConfigOption

    func run() async throws {
        let config = try options.load()
        let checks = await Doctor.run(config: config)
        for check in checks {
            let mark = check.ok ? "✓" : (check.optional ? "–" : "✗")
            print("\(mark) \(check.name): \(check.detail)")
        }
        if checks.contains(where: { !$0.ok && !$0.optional }) { throw ExitCode(1) }
    }
}
