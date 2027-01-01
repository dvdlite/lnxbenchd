import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// Changes, diffs and files of a real repository, and what's refused.
struct RepoTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-repo-\(UUID().uuidString)")
    var repo: String { root.appendingPathComponent("app").path }

    func git(_ arguments: String...) async {
        _ = await Git.run(["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments)
    }

    func write(_ text: String, _ path: String) throws {
        let url = URL(fileURLWithPath: repo).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// main with two files; branch feat with one more commit; then a
    /// change, a staged file, a new one, an ignored one, and symlinks.
    func makeRepo() async throws -> Repos {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        await git("init", "-q", "-b", "main")
        try write("one\ntwo\n", "README")
        try write("build/\n", ".gitignore")
        try write("print(1)\n", "src/app.py")
        try FileManager.default.createSymbolicLink(atPath: repo + "/outside", withDestinationPath: "/etc/hostname")
        try FileManager.default.createSymbolicLink(atPath: repo + "/inside", withDestinationPath: "README")
        await git("add", "-A")
        await git("commit", "-q", "-m", "first")
        await git("checkout", "-q", "-b", "feat")
        try write("print(2)\n", "src/app.py")
        await git("commit", "-q", "-am", "second")
        try write("one\nTWO\n", "README")
        try write("staged\n", "staged.txt")
        await git("add", "staged.txt")
        try write("new\n", "new.txt")
        try write("ignored\n", "build/out.bin")
        let repos = Repos(stateDirectory: root)
        await repos.setMaxAge(0)
        return repos
    }

    @Test func theChangesPanel() async throws {
        let repos = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = await repos.changes(path: repo)
        #expect(changes.branch == "feat")
        #expect(changes.isRepository)
        #expect(changes.staged.map(\.path) == ["staged.txt"])
        #expect(Set(changes.unstaged.map(\.path)) == ["README", "new.txt"])
        #expect(changes.unstaged.first { $0.path == "README" }?.additions == 1)
        #expect(changes.commits.map(\.subject) == ["second"])
        #expect(changes.againstBase.map(\.path) == ["src/app.py"])
        #expect(Set(changes.branches ?? []).isSuperset(of: ["main", "feat"]))
    }

    /// The remote's HEAD names the default branch, so the apps can point
    /// out a project that's moved off it.
    @Test func theDefaultBranch() async throws {
        _ = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await Git.defaultBranch(at: repo) == nil)
        await git("update-ref", "refs/remotes/origin/trunk", "HEAD")
        await git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk")
        #expect(await Git.defaultBranch(at: repo) == "trunk")
        #expect(NotableBranch.pick("feat", base: await Git.defaultBranch(at: repo)) == "feat")
        #expect(NotableBranch.pick("trunk", base: await Git.defaultBranch(at: repo)) == nil)
    }

    @Test func diffsOnlyForChangesThatAreThere() async throws {
        let repos = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = await repos.changes(path: repo)
        let readme = try #require(changes.unstaged.first { $0.path == "README" })
        let lines = await repos.diff(path: repo, change: readme)
        #expect(lines.contains { $0.kind == .added && $0.text == "TWO" })
        #expect(lines.contains { $0.kind == .removed && $0.text == "two" })
        let new = try #require(changes.unstaged.first { $0.path == "new.txt" })
        #expect(await repos.diff(path: repo, change: new).contains { $0.kind == .added && $0.text == "new" })
        // Made up by a client: an untracked "file" outside the project, which
        // git diff --no-index would happily read.
        var forged = new
        forged.path = "/etc/passwd"
        #expect(await repos.diff(path: repo, change: forged).isEmpty)
        forged.path = "../../../../etc/passwd"
        #expect(await repos.diff(path: repo, change: forged).isEmpty)
    }

    @Test func reviewingCode() async throws {
        let repos = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = await repos.changes(path: repo)
        let readme = try #require(changes.unstaged.first { $0.path == "README" })
        // The whole file around the change, for the client to fold.
        let whole = await repos.diff(path: repo, change: readme, forReview: true)
        #expect(whole.contains { $0.kind == .context && $0.text == "one" })
        // A commit on one page.
        let hash = try #require(changes.commits.first?.hash)
        let review = try #require(await repos.commitReview(path: repo, hash: hash))
        #expect(review.commit.subject == "second")
        #expect(review.diff.files.map(\.path) == ["src/app.py"])
        #expect(review.commit.additions == 1 && review.commit.deletions == 1)
        #expect(!review.truncated)
        #expect(await repos.commitReview(path: repo, hash: "--all") == nil)
        #expect(await repos.commitReview(path: repo, hash: "abcdef0123") == nil)
    }

    @Test func pickingTheBase() async throws {
        let repos = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await repos.setBase("main", path: repo))
        #expect(await repos.changes(path: repo).chosenBase == "main")
        #expect(await !repos.setBase("--output=/tmp/x", path: repo))
        #expect(await !repos.setBase("no-such-branch", path: repo))
        #expect(await repos.setBase(nil, path: repo))
        #expect(await repos.changes(path: repo).chosenBase == nil)
        // Kept for the next lnxbenchd.
        #expect(await Repos(stateDirectory: root).changes(path: repo).chosenBase == nil)
        #expect(await repos.setBase("main", path: repo))
        #expect(await Repos(stateDirectory: root).changes(path: repo).chosenBase == "main")
    }

    @Test func theFilesAndWhatCanBeRead() async throws {
        let repos = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = await repos.files(path: repo)
        #expect(Set(files.listing.paths).isSuperset(of: ["README", "src/app.py", "staged.txt", "new.txt", ".gitignore"]))
        #expect(!files.listing.paths.contains("build/out.bin"))
        #expect(await repos.read("README", path: repo) == .text("one\nTWO\n"))
        #expect(await repos.read("inside", path: repo) == .text("one\nTWO\n"))
        // Listed by git, but it points out of the project.
        #expect(files.listing.paths.contains("outside"))
        #expect(await repos.read("outside", path: repo) == .missing)
        for path in ["build/out.bin", ".git/config", "../app/README", "/etc/hostname", "src/../README", ""] {
            #expect(await repos.read(path, path: repo) == .missing)
        }
        // A change to a file moves the revision on, so open files reload.
        try await Task.sleep(for: .milliseconds(20))
        try write("print(3)\n", "src/app.py")
        let after = await repos.files(path: repo)
        #expect(after.revision == files.revision + 1)
        #expect(await repos.files(path: repo).revision == after.revision)
    }
}
