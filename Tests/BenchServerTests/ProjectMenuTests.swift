import BenchCore
import Foundation
import Testing

@testable import BenchServer

/// The Mac's project menu (the projectMenu feature): renaming, icons,
/// hidden worktrees, removing, and phone notifications, over the wire.
extension ProtocolTests {
    /// Sends `messages` after a hello and reads until the pong that follows
    /// them, so everything they caused has been sent.
    func ask(_ f: Fixture, _ messages: [ClientMessage]) async throws -> [ServerMessage] {
        try await talk(
            f.server, send: [.hello(token: f.token, device: "x")] + messages + [.ping],
            until: { if case .pong = $0 { true } else { false } }
        ).messages
    }

    func lastSnapshot(_ messages: [ServerMessage]) -> ProjectsSnapshot? {
        for message in messages.reversed() { if case .projects(let snapshot) = message { return snapshot } }
        return nil
    }

    func lastIcons(_ messages: [ServerMessage]) -> [UUID: Data]? {
        for message in messages.reversed() { if case .icons(let icons) = message { return icons } }
        return nil
    }

    static let tinyPNG = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!

    @Test func theProjectMenuIsOfferedOnlyWithAConfigFile() throws {
        #expect(try fixture(configFile: true).server.offeredFeatures.contains(CompanionFeature.projectMenu))
        #expect(try !fixture().server.offeredFeatures.contains(CompanionFeature.projectMenu))
    }

    @Test func renamingWritesTheConfigAndAnEmptyNameGoesBack() async throws {
        let f = try fixture(configFile: true)
        let id = Projects.id(for: f.project.path)
        var messages = try await ask(f, [.renameProject(projectID: id, name: "  New \"Name\" ")])
        var project = try #require(lastSnapshot(messages)?.projects.first)
        #expect(project.name == "New \"Name\"" && project.hasCustomName == true)
        #expect(try String(contentsOfFile: f.server.configPath!, encoding: .utf8).contains("name = \"New \\\"Name\\\"\""))
        messages = try await ask(f, [.renameProject(projectID: id, name: "")])
        project = try #require(lastSnapshot(messages)?.projects.first)
        #expect(project.name == "proj" && project.hasCustomName == false)
        #expect(try !String(contentsOfFile: f.server.configPath!, encoding: .utf8).contains("name = \"New"))
    }

    @Test func removingTakesTheProjectOutAndClosesItsTabs() async throws {
        let f = try fixture(configFile: true)
        let tab = try await f.server.sessions.start(projectPath: f.project.path, prompt: nil)
        #expect(await f.server.sessions.tabs(inProject: f.project.path) == [tab])
        let messages = try await ask(f, [.removeProject(projectID: Projects.id(for: f.project.path))])
        #expect(lastSnapshot(messages)?.projects.isEmpty == true)
        #expect(f.server.projects.projects.isEmpty)
        #expect(try !String(contentsOfFile: f.server.configPath!, encoding: .utf8).contains("[[project]]"))
        #expect(await f.server.sessions.tabs(inProject: f.project.path).isEmpty)
        // The folder stays.
        #expect(FileManager.default.fileExists(atPath: f.project.path))
    }

    @Test func worktreesMadeElsewhereShowAndCanBeHidden() async throws {
        let f = try fixture(configFile: true)
        func git(_ arguments: String...) async {
            _ = await Subprocess.run(["git", "-C", f.project.path, "-c", "user.name=t", "-c", "user.email=t@t"] + arguments)
        }
        await git("init", "-q")
        try Data("a\n".utf8).write(to: f.project.appendingPathComponent("a.txt"))
        await git("add", "a.txt")
        await git("commit", "-q", "-m", "first")
        let side = f.project.deletingLastPathComponent().appendingPathComponent("side").path
        await git("worktree", "add", "-q", "-b", "side", side)
        let parent = Projects.id(for: f.project.path), id = Projects.id(for: side)

        var listed = await f.server.projects.snapshot().projects
        let worktree = try #require(listed.first { $0.id == id })
        #expect(worktree.isExternalWorktree == true && worktree.parentID == parent && worktree.name == "side")
        #expect(f.server.projects.project(id)?.path == side)

        _ = try await ask(f, [.hideExternalWorktree(projectID: id)])
        listed = await f.server.projects.snapshot().projects
        #expect(!listed.contains { $0.id == id })
        #expect(listed.first { $0.id == parent }?.hasHiddenWorktrees == true)

        _ = try await ask(f, [.showHiddenWorktrees(projectID: parent)])
        listed = await f.server.projects.snapshot().projects
        #expect(listed.contains { $0.id == id })
        #expect(listed.first { $0.id == parent }?.hasHiddenWorktrees == false)
        // Discarding is only for the agents lnxbenchd made.
        await #expect(throws: Worktrees.Failure.self) { try await f.server.removeAgent(projectID: id) }
    }

    @Test func phoneNotificationsCanBeTurnedOffPerProject() async throws {
        let f = try fixture(configFile: true)
        let id = Projects.id(for: f.project.path)
        #expect(await f.server.projects.snapshot().projects.first?.notifiesPhone == true)
        let messages = try await ask(f, [.setNotifiesPhone(projectID: id, isOn: false)])
        #expect(lastSnapshot(messages)?.projects.first?.notifiesPhone == false)
        // Kept in the state folder, so it lasts a restart.
        #expect(!ProjectSettings(stateDirectory: f.server.config.stateDirectory).notifiesPhone(f.project.path))
    }

    @Test func anIconIsSetSentAndPutInTheTrashWhenReset() async throws {
        let f = try fixture(configFile: true)
        let trash = f.project.deletingLastPathComponent().appendingPathComponent("data")
        Trash.dataHome.withLock { $0 = trash }
        defer { Trash.dataHome.withLock { $0 = nil } }
        let id = Projects.id(for: f.project.path)
        let file = f.project.appendingPathComponent(".bench/icon.png")

        var messages = try await ask(f, [.setProjectIcon(projectID: id, image: Self.tinyPNG, fileExtension: "png")])
        #expect(FileManager.default.fileExists(atPath: file.path))
        let png = try #require(lastIcons(messages)?[id])
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(lastSnapshot(messages)?.projects.first?.hasCustomIcon == true)

        messages = try await ask(f, [.setProjectIcon(projectID: id, image: Data("not an image".utf8), fileExtension: "png")])
        #expect(messages.contains { if case .problem = $0 { true } else { false } })

        messages = try await ask(f, [.setProjectIcon(projectID: id, image: nil, fileExtension: nil)])
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(lastIcons(messages)?[id] == nil)
        #expect(lastSnapshot(messages)?.projects.first?.hasCustomIcon == false)
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("Trash/files/icon.png").path))
        let info = try String(contentsOf: trash.appendingPathComponent("Trash/info/icon.png.trashinfo"), encoding: .utf8)
        #expect(info.hasPrefix("[Trash Info]\nPath=\(file.path)\nDeletionDate="))
    }
}

struct ProjectIconFindingTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-icons-\(UUID().uuidString)")

    func write(_ data: Data, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    @Test func aPickedIconBeatsAnAppIconWhichBeatsAWebLogo() throws {
        try write(ProtocolTests.tinyPNG, "public/favicon.png")
        #expect(ProjectIcons.findIcon(in: root)?.path.hasSuffix("public/favicon.png") == true)
        // A bigger image in the app icon set wins within it.
        var wide = [UInt8](ProtocolTests.tinyPNG)
        wide[19] = 64
        try write(ProtocolTests.tinyPNG, "App/Assets.xcassets/AppIcon.appiconset/small.png")
        try write(Data(wide), "App/Assets.xcassets/AppIcon.appiconset/big.png")
        #expect(ProjectIcons.findIcon(in: root)?.lastPathComponent == "big.png")
        try write(ProtocolTests.tinyPNG, ".bench/icon.png")
        #expect(ProjectIcons.findIcon(in: root)?.path.hasSuffix(".bench/icon.png") == true)
    }

    @Test func widthsComeFromPNGAndJPEGHeaders() {
        #expect(ImageSize.width(of: [UInt8](ProtocolTests.tinyPNG)) == 1)
        // SOI, an APP0 segment of 4 bytes, then SOF0 with height 2 and width 300.
        let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x00, 0x00, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0x00, 0x02, 0x01, 0x2C]
        #expect(ImageSize.width(of: jpeg) == 300)
        #expect(ImageSize.width(of: [0x00, 0x01]) == nil)
    }

    @Test func onlyImagesAreTakenAsIcons() {
        #expect(ProjectIcons.looksLikeAnImage(ProtocolTests.tinyPNG))
        #expect(ProjectIcons.looksLikeAnImage(Data("<?xml version=\"1.0\"?><svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)))
        #expect(!ProjectIcons.looksLikeAnImage(Data("#!/bin/sh\nrm -rf ~\n".utf8)))
    }
}
