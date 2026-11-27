import Foundation
import Logging
import Testing
@testable import BenchServer

struct ConfigEditingTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-edit-\(UUID().uuidString)")

    func folder(_ name: String) throws -> String {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @Test func addingKeepsTheRestOfTheFile() throws {
        let app = try folder("app")
        let text = "# my config\nname = \"lab\"  # the host\n\n# projects below\n[[project]]\npath = \"/srv/old\"\n"
        let added = try ConfigEditing.adding(path: app, name: "My \"App\"", to: text)
        #expect(added.text.hasPrefix(text))
        #expect(added.text.hasSuffix("\n[[project]]\npath = \"\(app)\"\nname = \"My \\\"App\\\"\"\n"))
        let config = try Config.parse(Data(added.text.utf8))
        #expect(config.name == "lab")
        #expect(config.projects.map(\.path) == ["/srv/old", app])
        #expect(config.projects.last?.name == "My \"App\"")
    }

    @Test func renamingSetsReplacesAndRemovesTheName() throws {
        let text =
            "[[project]]\npath = \"/srv/a\"  # first\n\n# b next\n[[project]]\n# its name:\nname = \"Bee\"\npath = \"/srv/b\"\n"
        let named = try ConfigEditing.renaming(path: "/srv/a", to: "Ay \"one\"", in: text)
        #expect(named.hasPrefix("[[project]]\npath = \"/srv/a\"  # first\nname = \"Ay \\\"one\\\"\"\n\n# b next\n"))
        let renamed = try ConfigEditing.renaming(path: "/srv/b/", to: "Bea", in: named)
        #expect(try Config.parse(Data(renamed.utf8)).projects.map(\.name) == ["Ay \"one\"", "Bea"])
        #expect(renamed.contains("# its name:\nname = \"Bea\"\npath = \"/srv/b\""))
        let back = try ConfigEditing.renaming(path: "/srv/b", to: nil, in: renamed)
        #expect(try Config.parse(Data(back.utf8)).projects.map(\.name) == ["Ay \"one\"", nil])
        #expect(!back.contains("Bea"))
        #expect(throws: ConfigEditing.Problem.notFound("/srv/c")) { try ConfigEditing.renaming(path: "/srv/c", to: "C", in: text) }
    }

    @Test func addingIntoAnEmptyOrMissingFile() throws {
        let app = try folder("app")
        let added = try ConfigEditing.adding(path: app, name: nil, to: "")
        #expect(added.text == "[[project]]\npath = \"\(app)\"\n")
    }

    @Test func pathsAreTidiedAndHomeIsWrittenAsTilde() throws {
        let app = try folder("app")
        #expect(ConfigEditing.absolute("./app/../app/", base: root.path) == app)
        #expect(ConfigEditing.absolute("~/x") == Paths.home + "/x")
        #expect(Paths.abbreviatingHome(Paths.home + "/projects/x") == "~/projects/x")
        // Relative to where the command runs.
        let added = try ConfigEditing.adding(path: "app", name: nil, to: "", base: root.path)
        #expect(added.path == app)
    }

    @Test func refusesWhatIsntAFolderOrIsAlreadyThere() throws {
        let app = try folder("app")
        let file = root.appendingPathComponent("file.txt")
        try Data().write(to: file)
        #expect(throws: ConfigEditing.Problem.notAFolder(file.path)) { try ConfigEditing.adding(path: file.path, name: nil, to: "") }
        #expect(throws: ConfigEditing.Problem.notAFolder(root.path + "/nope")) {
            try ConfigEditing.adding(path: root.path + "/nope", name: nil, to: "")
        }
        let once = try ConfigEditing.adding(path: app, name: nil, to: "")
        #expect(throws: ConfigEditing.Problem.alreadyThere(app)) { try ConfigEditing.adding(path: app + "/", name: nil, to: once.text) }
    }

    @Test func removingByPathOrNameLeavesTheNeighboursComments() throws {
        let text = """
            name = "lab"

            [[project]]
            path = "/srv/a"
            name = "A"

            # B is the important one
            [[project]]
            path = "/srv/b"

            [[project]]
            path = "/srv/c"
            name = "C"

            """
        let noA = try ConfigEditing.removing("A", from: text)
        #expect(noA.path == "/srv/a")
        #expect(
            noA.text
                == "name = \"lab\"\n\n# B is the important one\n[[project]]\npath = \"/srv/b\"\n\n[[project]]\npath = \"/srv/c\"\nname = \"C\"\n"
        )
        let noB = try ConfigEditing.removing("/srv/b/", from: text)
        #expect(try Config.parse(Data(noB.text.utf8)).projects.map(\.path) == ["/srv/a", "/srv/c"])
        // The comment above B was about B's place in the file; it stays.
        #expect(noB.text.contains("# B is the important one"))
        let noC = try ConfigEditing.removing("C", from: text)
        #expect(try Config.parse(Data(noC.text.utf8)).projects.map(\.path) == ["/srv/a", "/srv/b"])
        #expect(throws: ConfigEditing.Problem.notFound("D")) { try ConfigEditing.removing("D", from: text) }
    }

    @Test func aNameTwiceNeedsThePath() throws {
        let text = "[[project]]\npath = \"/a/x\"\nname = \"X\"\n\n[[project]]\npath = \"/b/x\"\nname = \"X\"\n"
        #expect(throws: ConfigEditing.Problem.ambiguous("X", ["/a/x", "/b/x"])) { try ConfigEditing.removing("X", from: text) }
    }

    @Test func savingKeepsThePermissions() throws {
        let file = root.appendingPathComponent("config.toml").path
        try ConfigEditing.save("name = \"a\"\n", to: file)
        #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file)
        try ConfigEditing.save("name = \"b\"\n", to: file)
        #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o640)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "name = \"b\"\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["config.toml"])
    }

    @Test func aRunningServerFollowsTheFile() async throws {
        let a = try folder("a"), b = try folder("b")
        let file = root.appendingPathComponent("config.toml").path
        try ConfigEditing.save("[[project]]\npath = \"\(a)\"\n", to: file)
        var logger = Logger(label: "test")
        logger.logLevel = .critical
        let server = Server(config: try Config.load(path: file), logger: logger)
        let watch = Task { await server.followConfig(at: file, every: .milliseconds(50)) }
        defer { watch.cancel() }

        func waitFor(_ paths: [String]) async throws {
            for _ in 0..<100 where server.projects.projects.map(\.path) != paths { try await Task.sleep(for: .milliseconds(20)) }
            #expect(server.projects.projects.map(\.path) == paths)
        }
        let text = try String(contentsOfFile: file, encoding: .utf8)
        try ConfigEditing.save(try ConfigEditing.adding(path: b, name: nil, to: text).text, to: file)
        try await waitFor([a, b])
        // A broken file changes nothing.
        try ConfigEditing.save("[[project]\n", to: file)
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.projects.projects.map(\.path) == [a, b])
        try ConfigEditing.save("[[project]]\npath = \"\(b)\"\n", to: file)
        try await waitFor([b])
    }
}
