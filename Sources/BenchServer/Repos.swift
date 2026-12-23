import BenchCore
import BenchSyntax
import Foundation

/// Changes, diffs and files for the projects clients are looking at:
/// upstream's `RepoMonitor` and `FileListMonitor` without FSEvents. Each
/// project is read again when asked and its last read is older than
/// `maxAge`, so only what someone has open costs anything.
public actor Repos {
    struct Repo {
        var changes: ChangesSnapshot?
        var changesAt = Date.distantPast
        var git: GitSnapshot?
        var listing: FileListing?
        var listedAt = Date.distantPast
        /// Goes up when a listed file changes, so open files reload.
        var revision = 0
        var newest: Date?
    }

    private var repos: [String: Repo] = [:]
    /// The branch each project's changes are compared against, when not
    /// the default. Kept in `bases.json`.
    private var bases: [String: String]
    private let basesFile: URL?
    /// How old a read may be before it's done again.
    var maxAge: TimeInterval = 3

    public init(stateDirectory: URL?) {
        basesFile = stateDirectory?.appendingPathComponent("bases.json")
        bases =
            basesFile.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    func setMaxAge(_ seconds: TimeInterval) { maxAge = seconds }

    // MARK: Changes

    /// The Changes panel for a project: what's staged, unstaged and on
    /// the branch, its commits, and the branches to compare against.
    func changes(path: String, fresh: Bool = false) async -> ChangesSnapshot {
        if !fresh, let repo = repos[path], let changes = repo.changes, Date.now.timeIntervalSince(repo.changesAt) < maxAge {
            return changes
        }
        let client = GitClient(root: URL(fileURLWithPath: path))
        let chosen = bases[path]
        async let snapshot = client.snapshot(baseOverride: chosen)
        async let branches = client.branches()
        let (git, list) = await (snapshot, branches)
        let changes = git.changesSnapshot(branches: list, chosenBase: chosen)
        repos[path, default: Repo()].changes = changes
        repos[path, default: Repo()].git = git
        repos[path, default: Repo()].changesAt = .now
        return changes
    }

    /// Compares a project's changes against another branch, or the
    /// default again with nil. Only a branch git listed, so nothing that
    /// isn't one reaches git.
    func setBase(_ ref: String?, path: String) async -> Bool {
        if let ref {
            guard Self.isRefName(ref), await changes(path: path).branches?.contains(ref) == true else { return false }
        }
        bases[path] = ref
        if let basesFile, let data = try? JSONEncoder().encode(bases) {
            try? data.write(to: basesFile, options: .atomic)
        }
        repos[path]?.changesAt = .distantPast
        return true
    }

    /// One file's diff, for a change that's in the project's latest
    /// snapshot. A change a client made up (a path outside the project,
    /// say, which `git diff --no-index` would read) gets nothing.
    func diff(path: String, change: FileChange, forReview: Bool = false) async -> [DiffLine] {
        let snapshot = await changes(path: path)
        let known = snapshot.staged + snapshot.unstaged + snapshot.againstBase
        guard known.contains(where: { $0.path == change.path && $0.section == change.section && $0.oldPath == change.oldPath }),
            Self.isInside(change.path), change.oldPath.map(Self.isInside) ?? true
        else { return [] }
        let client = GitClient(root: URL(fileURLWithPath: path))
        let baseRef = repos[path]?.git?.baseRef
        // For review, the whole file around the changes, for the client to
        // fold, with its code colored; a huge file goes back to just the
        // changes. From upstream's `CompanionSnapshots.diff`.
        var lines = DiffParser.parse(await client.diff(for: change, baseRef: baseRef, wholeFile: forReview))
        guard forReview else { return lines }
        if lines.count > 30_000 { lines = DiffParser.parse(await client.diff(for: change, baseRef: baseRef)) }
        return await SyntaxColors.shared.colored(lines, path: change.path)
    }

    /// One commit on one page: its message and every file's diff, its code
    /// colored. A huge commit is cut off after `lineLimit` lines, at a
    /// file's start. From upstream's `CompanionSnapshots.commitReview`.
    func commitReview(path: String, hash: String, lineLimit: Int = 20_000) async -> CommitReview? {
        guard Self.isCommitHash(hash) else { return nil }
        let git = GitClient(root: URL(fileURLWithPath: path))
        guard var commit = await git.commit(hash) else { return nil }
        let text = await git.reviewDiff(commit: hash, baseRef: nil)
        var diff = ReviewDiff(parsing: text)
        var truncated = false
        if diff.lines.count > lineLimit {
            truncated = true
            // Keep whole files only, so none ends partway through.
            let kept = diff.files.filter { $0.headerLine < lineLimit }
            let end = diff.files.first { $0.headerLine >= lineLimit }?.headerLine ?? diff.lines.count
            diff.files = kept
            diff.lines = Array(diff.lines[..<end])
        }
        for (index, file) in diff.files.enumerated() {
            let range = diff.lineRange(ofFileAt: index)
            guard !range.isEmpty else { continue }
            let colored = await SyntaxColors.shared.colored(Array(diff.lines[range]), path: file.path)
            diff.lines.replaceSubrange(range, with: colored)
        }
        commit.additions = diff.files.reduce(0) { $0 + $1.additions }
        commit.deletions = diff.files.reduce(0) { $0 + $1.deletions }
        return CommitReview(commit: commit, diff: diff, truncated: truncated)
    }

    // MARK: Files

    /// The project's files as git sees them, and a revision that goes up
    /// when one of them changes.
    func files(path: String) async -> (listing: FileListing, revision: Int) {
        if let repo = repos[path], let listing = repo.listing, Date.now.timeIntervalSince(repo.listedAt) < maxAge {
            return (listing, repo.revision)
        }
        let root = URL(fileURLWithPath: path)
        let listing = await FileLister.list(root)
        let newest = Self.newest(listing.paths, in: root)
        var repo = repos[path] ?? Repo()
        if repo.listing != nil, repo.listing != listing || repo.newest != newest { repo.revision += 1 }
        repo.listing = listing
        repo.newest = newest
        repo.listedAt = .now
        repos[path] = repo
        return (listing, repo.revision)
    }

    /// One file, if it's in the list and really inside the project: a
    /// listed symlink that points elsewhere isn't followed out.
    /// After upstream's `CompanionServer.isListed` and `FileReader`.
    func read(_ file: String, path: String) async -> FileContent {
        guard let target = await listedFile(file, in: path) else { return .missing }
        // Leave room under the 32 MB message limit for the encoding.
        return await Task.detached(priority: .userInitiated) { FileReader.read(URL(fileURLWithPath: target), imageLimit: 12 << 20) }.value
    }

    /// Some of a file's bytes, for playing a video or showing a PDF as it
    /// arrives (the fileParts feature): the same files `read` offers. After
    /// upstream's `CompanionServer` `readFilePart`.
    func readPart(_ file: String, path: String, offset: Int, length: Int) async -> FilePart? {
        guard let target = await listedFile(file, in: path) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            try? FilePart.read(URL(fileURLWithPath: target), offset: offset, length: length)
        }.value
    }

    /// Where a file the project's list offers is, inside the project (a
    /// listed symlink that points elsewhere isn't).
    private func listedFile(_ file: String, in path: String) async -> String? {
        guard Self.isInside(file), await files(path: path).listing.paths.contains(file) else { return nil }
        let root = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let target = URL(fileURLWithPath: path).appendingPathComponent(file).resolvingSymlinksInPath().path
        return target.hasPrefix(root + "/") ? target : nil
    }

    /// Replaces one text file for a client's file tab: only a file the
    /// list offers, and only inside the project (a listed symlink that
    /// points elsewhere is refused). Returns why it couldn't, or nil once
    /// it's on disk. After upstream's `CompanionServer.write(_:toPath:in:)`
    /// and `FileDrafts.write`, which keeps the file's permissions.
    func write(_ text: String, to file: String, path: String) async -> String? {
        guard Self.isInside(file), await files(path: path).listing.paths.contains(file) else { return "It's no longer in the project." }
        let root = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let target = URL(fileURLWithPath: path).appendingPathComponent(file).resolvingSymlinksInPath()
        guard target.path.hasPrefix(root + "/") else { return "It's a link to a file outside the project." }
        let problem: String? = await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            let permissions = (try? manager.attributesOfItem(atPath: target.path))?[.posixPermissions]
            do {
                try Data(text.utf8).write(to: target, options: .atomic)
            } catch {
                return "Couldn't save it: \(error.localizedDescription)"
            }
            if let permissions { try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path) }
            return nil
        }.value
        // Read again next time, so the new contents reach open tabs.
        repos[path]?.listedAt = .distantPast
        repos[path]?.changesAt = .distantPast
        uncommitted[path]?.at = .distantPast
        return problem
    }

    // MARK: Uncommitted lines

    private var uncommitted: [String: (additions: Int, deletions: Int, at: Date, working: Bool)] = [:]
    /// How old a project's uncommitted count may get while nothing stops.
    var uncommittedMaxAge: TimeInterval = 30

    /// Lines added and removed that aren't committed, staged or not, for
    /// the sidebar's rows. Read when first asked, when the project's agents
    /// stop working, and at most every `uncommittedMaxAge` otherwise. Nil
    /// for a folder that isn't a repository. After upstream's
    /// `CompanionSnapshots.build` (`uncommittedAdditions`).
    func uncommittedLines(path: String, working: Bool) async -> (additions: Int, deletions: Int)? {
        let known = uncommitted[path]
        let stopped = known?.working == true && !working
        if let known, !stopped, Date.now.timeIntervalSince(known.at) < uncommittedMaxAge {
            uncommitted[path]?.working = working
            return (known.additions, known.deletions)
        }
        let changes = await changes(path: path, fresh: stopped)
        guard changes.isRepository else {
            uncommitted[path] = nil
            return nil
        }
        let all = changes.staged + changes.unstaged
        let counted = (additions: all.reduce(0) { $0 + $1.additions }, deletions: all.reduce(0) { $0 + $1.deletions })
        uncommitted[path] = (counted.additions, counted.deletions, .now, working)
        return counted
    }

    /// Forgets what nobody is looking at.
    func keep(paths: Set<String>) {
        for path in repos.keys where !paths.contains(path) { repos[path] = nil }
    }

    // MARK: Checks

    /// A path inside the project: relative, no `..`, not in `.git`.
    static func isInside(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return !path.isEmpty && !path.hasPrefix("/") && !parts.contains("..") && !parts.contains(".git")
    }

    /// From upstream's `CompanionServer.isCommitHash`.
    static func isCommitHash(_ hash: String) -> Bool {
        (4...64).contains(hash.count) && hash.allSatisfy { $0.isHexDigit }
    }

    /// A branch or remote name as git allows them, and never something git
    /// would take for an option. From upstream's `CompanionServer.isRefName`.
    static func isRefName(_ ref: String) -> Bool {
        !ref.isEmpty && !ref.hasPrefix("-") && !ref.contains("..") && ref.count <= 256
            && ref.allSatisfy { !$0.isWhitespace && !$0.isNewline && $0.asciiValue.map { $0 >= 32 && $0 != 127 } ?? true }
            && !ref.contains { ["~", "^", ":", "?", "*", "[", "\\"].contains(String($0)) }
    }

    /// When the most recently changed of these files changed.
    private static func newest(_ paths: [String], in root: URL) -> Date? {
        var newest: Date?
        for path in paths {
            guard
                let date = (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path))?[.modificationDate]
                    as? Date
            else { continue }
            if date > newest ?? .distantPast { newest = date }
        }
        return newest
    }
}
