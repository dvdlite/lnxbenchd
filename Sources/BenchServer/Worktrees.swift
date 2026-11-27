import BenchCore
import Foundation

/// An agent on a branch: a git worktree lnxbenchd made for a configured
/// project, shown in the sidebar under that project. After upstream's
/// `Bench/Git/Worktrees.swift` and `AgentLauncher.swift`, with the same
/// folders (`<repo>.worktrees/<branch>`, from BenchCore's `WorktreePaths`).
public struct AgentWorktree: Codable, Sendable, Equatable {
    public var path: String
    public var branch: String
    public var base: String?
    /// The configured project it belongs to.
    public var parentPath: String
    public var created: Date
}

/// The worktrees lnxbenchd made, kept in `worktrees.json` in the state
/// directory. Only these are ever removed by lnxbenchd.
public final class WorktreeStore: Sendable {
    let file: URL?
    private let list: Shared<[AgentWorktree]>

    /// `stateDirectory` nil keeps them in memory only.
    public init(stateDirectory: URL?) {
        file = stateDirectory?.appendingPathComponent("worktrees.json")
        let saved = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([AgentWorktree].self, from: $0) }
        list = Shared(saved ?? [])
    }

    public var all: [AgentWorktree] { list.withLock { $0 } }

    func add(_ worktree: AgentWorktree) {
        save(
            list.withLock {
                $0.append(worktree); return $0
            })
    }

    func remove(path: String) {
        save(
            list.withLock {
                $0.removeAll { $0.path == path }; return $0
            })
    }

    private func save(_ worktrees: [AgentWorktree]) {
        guard let file, let data = try? JSONEncoder().encode(worktrees) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

enum Worktrees {
    struct Failure: Error, CustomStringConvertible, Equatable {
        var message: String
        var description: String { message }
    }

    /// Makes a worktree for `branch`, creating the branch from `base` if it
    /// doesn't exist yet. Returns its folder. From upstream's `Worktrees.create`.
    static func create(repo: String, branch: String, base: String?) async throws -> String {
        let branch = branch.trimmingCharacters(in: .whitespaces)
        guard !branch.isEmpty, !branch.hasPrefix("-"), await Git.run(["-C", repo, "check-ref-format", "--branch", branch]) != nil else {
            throw Failure(message: "“\(branch)” isn't a valid branch name.")
        }
        if let base, base.hasPrefix("-") || base.isEmpty { throw Failure(message: "“\(base)” isn't a branch to start from.") }
        if let path = await checkedOutBranches(repo: repo)[branch] {
            throw Failure(
                message: "\(branch) is already checked out in \(URL(fileURLWithPath: path).lastPathComponent). Pick another branch name.")
        }
        let folder = WorktreePaths.folder(forRepo: URL(fileURLWithPath: repo), branch: branch, chosenFolder: nil)
        if FileManager.default.fileExists(atPath: folder.path) {
            throw Failure(message: "There's already a folder at \(folder.path).")
        }
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        let exists = await Git.run(["-C", repo, "rev-parse", "--verify", "-q", "refs/heads/\(branch)"]) != nil
        let arguments =
            exists
            ? ["-C", repo, "worktree", "add", folder.path, branch]
            : ["-C", repo, "worktree", "add", "-b", branch, folder.path] + (base.map { [$0] } ?? [])
        let result = await Subprocess.run(["git"] + arguments)
        guard result.status == 0 else {
            removeIfEmpty(folder.deletingLastPathComponent())
            throw Failure(message: result.error.isEmpty ? "git couldn't make the worktree." : result.error)
        }
        return folder.path
    }

    /// Branches already checked out somewhere, mapped to their folders.
    static func checkedOutBranches(repo: String) async -> [String: String] {
        guard let text = await Git.run(["-C", repo, "worktree", "list", "--porcelain"]) else { return [:] }
        var result: [String: String] = [:]
        for entry in WorktreeList.parse(text) {
            if let branch = entry.branch { result[branch] = entry.path }
        }
        return result
    }

    /// The branch new agents start from: main (without `origin/`) if it
    /// exists locally, else the checked-out branch, else the first one.
    /// From upstream's `AgentLauncher.preferredBase`.
    static func preferredBase(repo: String) async -> String? {
        let all = (await Git.run(["-C", repo, "for-each-ref", "--format=%(refname:short)", "refs/heads"]) ?? "")
            .split(separator: "\n").map(String.init)
        let here = await Git.run(["-C", repo, "symbolic-ref", "--short", "-q", "HEAD"])
        let remote = await Git.run(["-C", repo, "rev-parse", "--abbrev-ref", "origin/HEAD"])
        let main = remote.map { $0.hasPrefix("origin/") ? String($0.dropFirst("origin/".count)) : $0 }
        return [main, here, "main", "master"].compactMap { $0 }.first { all.contains($0) } ?? all.first
    }

    /// Copies setup files (like .env) from the repo into a new worktree.
    /// Missing files are skipped. From upstream's `Worktrees.copy`.
    @discardableResult
    static func copy(_ files: [String], from repo: String, to worktree: String) -> [String] {
        let fm = FileManager.default
        var copied: [String] = []
        for file in files {
            let name = file.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains("..") else { continue }
            let source = URL(fileURLWithPath: repo).appendingPathComponent(name)
            let target = URL(fileURLWithPath: worktree).appendingPathComponent(name)
            guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path) else { continue }
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.copyItem(at: source, to: target)) != nil { copied.append(name) }
        }
        return copied
    }

    /// Files people usually keep out of git but need to run the project.
    static func suggestedSetupFiles(repo: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: repo)) ?? []
        return names.filter { $0.hasPrefix(".env") && !$0.hasSuffix(".example") && !$0.hasSuffix(".sample") }.sorted()
    }

    /// Moves a worktree's folder out of the way (instant, and either works
    /// or changes nothing), then deletes it in the background. Throws if
    /// it couldn't be moved, before anything else has changed.
    static func takeAway(_ path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let folder = URL(fileURLWithPath: path)
        let doomed = folder.deletingLastPathComponent()
            .appendingPathComponent(".\(folder.lastPathComponent).\(UUID().uuidString.prefix(8)).bench-deleting")
        do {
            try FileManager.default.moveItem(at: folder, to: doomed)
        } catch {
            throw Failure(message: "Couldn't delete \(folder.lastPathComponent): \(error)")
        }
        Task.detached(priority: .utility) {
            // Something still running in there can add files mid-delete;
            // a second pass gets them.
            if (try? FileManager.default.removeItem(at: doomed)) == nil { try? FileManager.default.removeItem(at: doomed) }
            removeIfEmpty(doomed.deletingLastPathComponent())
        }
    }

    /// Tells git the worktree is gone and deletes its branch (-D: a
    /// squash-merged branch looks unmerged to git).
    static func forget(_ worktree: AgentWorktree) async {
        _ = await Git.run(["-C", worktree.parentPath, "worktree", "prune"])
        _ = await Git.run(["-C", worktree.parentPath, "branch", "-D", worktree.branch])
        removeIfEmpty(URL(fileURLWithPath: worktree.path).deletingLastPathComponent())
    }

    /// The shared `<repo>.worktrees` folder, once its last worktree is gone.
    static func removeIfEmpty(_ shared: URL) {
        guard WorktreePaths.canRemoveWhenEmpty(shared, chosenFolder: nil),
            (try? FileManager.default.contentsOfDirectory(atPath: shared.path))?.isEmpty == true
        else { return }
        try? FileManager.default.removeItem(at: shared)
    }
}
