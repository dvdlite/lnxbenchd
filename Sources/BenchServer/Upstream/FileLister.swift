import BenchCore
import Foundation

// From upstream's Bench/Git/FileListMonitor.swift: `FileLister` and
// `FileReader`, unchanged. The monitor itself (FSEvents) is left out:
// lnxbenchd lists again on its own tick. See UPSTREAM.md.

nonisolated enum FileLister {
    /// More than this and the sidebar would be more noise than help.
    static let limit = 20_000

    /// Git's view of the folder when it's a repository (tracked files plus
    /// new ones, minus ignored ones), else a walk that skips hidden files.
    /// Repositories nested inside either are listed by their own git, so
    /// their ignored files (node_modules, build output) stay out too.
    static func list(_ root: URL) async -> FileListing {
        var paths: [String] = []
        let complete = await collect(root, prefix: "", into: &paths)
        return FileListing(paths: paths, truncated: !complete)
    }

    /// Adds the files under `folder` to `paths`, each prefixed with
    /// `prefix`. Returns false once the limit is reached.
    private static func collect(_ folder: URL, prefix: String, into paths: inout [String]) async -> Bool {
        guard let data = try? await GitClient(root: folder).run(["ls-files", "-z", "--cached", "--others", "--exclude-standard"]) else {
            return await walk(folder, prefix: prefix, into: &paths)
        }
        let fileManager = FileManager()
        var seen = Set<String>()
        var nested: [String] = []
        for slice in data.split(separator: 0) {
            let path = String(decoding: Data(slice), as: UTF8.self)  // lnxbenchd: a slice can trap String(decoding:) on Linux
            guard !seen.contains(path) else { continue }
            seen.insert(path)
            // Deleted files stay in git's index until the change is
            // committed. Folders are submodules or repositories inside
            // this one, which git doesn't look into.
            var isDirectory: ObjCBool = false
            let url = folder.appendingPathComponent(path)
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                if isRepository(url, fileManager) { nested.append(trimmingSlash(path)) }
                continue
            }
            paths.append(prefix + path)
            if paths.count >= limit { return false }
        }
        for path in nested {
            guard await collect(folder.appendingPathComponent(path), prefix: prefix + path + "/", into: &paths) else { return false }
        }
        return true
    }

    /// Every regular file under the folder, skipping hidden ones, a level
    /// at a time so every top-level folder shows up even when the limit
    /// cuts the list short.
    private static func walk(_ root: URL, prefix: String, into paths: inout [String]) async -> Bool {
        let fileManager = FileManager()
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isPackageKey]
        var queue: [(url: URL, path: String)] = [(root, prefix)]
        var index = 0
        while index < queue.count {
            let (folder, folderPath) = queue[index]
            index += 1
            guard let items = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                   options: [.skipsHiddenFiles]) else { continue }
            for url in items {
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
                let path = folderPath + url.lastPathComponent
                if values.isRegularFile == true {
                    paths.append(path)
                    if paths.count >= limit { return false }
                } else if values.isDirectory == true, values.isPackage != true {
                    if isRepository(url, fileManager) {
                        guard await collect(url, prefix: path + "/", into: &paths) else { return false }
                    } else {
                        queue.append((url, path + "/"))
                    }
                }
            }
        }
        return true
    }

    /// A folder with its own .git: a folder for a clone, a file for a
    /// worktree or submodule.
    private static func isRepository(_ folder: URL, _ fileManager: FileManager) -> Bool {
        fileManager.fileExists(atPath: folder.appendingPathComponent(".git").path)
    }

    private static func trimmingSlash(_ path: String) -> String {
        path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

nonisolated enum FileReader {
    /// Text past this is too slow to show and rarely worth reading here.
    static let textLimit = 2 << 20
    static let imageLimit = 16 << 20
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif", "bmp", "ico", "icns"]

    static func read(_ url: URL, imageLimit: Int = imageLimit) -> FileContent {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return .missing }
        let size = (attributes[.size] as? Int) ?? 0
        if attributes[.type] as? FileAttributeType == .typeDirectory { return .binary(size: 0) }
        if imageExtensions.contains(url.pathExtension.lowercased()) {
            guard size <= imageLimit else { return .tooLarge(size: size) }
            guard let data = try? Data(contentsOf: url) else { return .missing }
            return .image(data)
        }
        guard size <= textLimit else { return .tooLarge(size: size) }
        guard let data = try? Data(contentsOf: url) else { return .missing }
        // A zero byte early on is the usual sign of a binary file.
        if data.prefix(8000).contains(0) { return .binary(size: size) }
        if let text = String(data: data, encoding: .utf8) { return .text(text) }
        return .binary(size: size)
    }
}
