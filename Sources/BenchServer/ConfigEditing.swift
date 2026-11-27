import Foundation
import TOMLDecoder

/// Adds and removes `[[project]]` blocks in `config.toml` as text, so the
/// rest of the file (comments, order, other settings) stays as written.
/// Every change is parsed back before it's saved.
public enum ConfigEditing {
    public enum Problem: Error, CustomStringConvertible, Equatable {
        case notAFolder(String)
        case alreadyThere(String)
        case notFound(String)
        case ambiguous(String, [String])
        case wouldBreak(String)

        public var description: String {
            switch self {
            case .notAFolder(let path): "Not a folder: \(path)"
            case .alreadyThere(let path): "Already a project: \(path)"
            case .notFound(let what): "No project with that path or name: \(what)"
            case .ambiguous(let what, let paths): "Several projects are called \(what): \(paths.joined(separator: ", ")). Use the path."
            case .wouldBreak(let reason): "That change would make the config invalid: \(reason)"
            }
        }
    }

    /// An absolute, tidy path: `~` expanded, relative to `base`, without
    /// `.`, `..` or a trailing slash.
    public static func absolute(_ path: String, base: String = FileManager.default.currentDirectoryPath) -> String {
        let expanded = Paths.expand(path)
        let full = expanded.hasPrefix("/") ? expanded : base + "/" + expanded
        return URL(fileURLWithPath: full).standardizedFileURL.path
    }

    /// The config with a project added for `path` (which must be a folder),
    /// and the path as written: under the home folder it's `~/…`.
    public static func adding(
        path: String, name: String?, to text: String,
        base: String = FileManager.default.currentDirectoryPath
    ) throws -> (text: String, path: String) {
        let full = absolute(path, base: base)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isFolder), isFolder.boolValue else {
            throw Problem.notAFolder(full)
        }
        let current = try parse(text)
        guard !current.projects.contains(where: { absolute($0.path) == full }) else { throw Problem.alreadyThere(full) }
        let written = Paths.abbreviatingHome(full)
        var block = "[[project]]\npath = \(quote(written))\n"
        if let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty { block += "name = \(quote(name))\n" }
        var result = text
        if !result.isEmpty, !result.hasSuffix("\n") { result += "\n" }
        if !result.isEmpty, !result.hasSuffix("\n\n") { result += "\n" }
        result += block
        _ = try parse(result)
        return (result, written)
    }

    /// The config without the project whose path or name is `what`, and
    /// the removed project's path.
    public static func removing(
        _ what: String, from text: String,
        base: String = FileManager.default.currentDirectoryPath
    ) throws -> (text: String, path: String) {
        var lines = text.components(separatedBy: "\n")
        let blocks = projectBlocks(in: lines)
        let full = absolute(what, base: base)
        var matches = blocks.filter { absolute($0.project.path) == full }
        if matches.isEmpty { matches = blocks.filter { $0.project.name == what } }
        guard let match = matches.first else { throw Problem.notFound(what) }
        guard matches.count == 1 else { throw Problem.ambiguous(what, matches.map(\.project.path)) }
        lines.removeSubrange(match.lines)
        // No run of blank lines where the block was.
        let at = match.lines.lowerBound
        while at < lines.count, at > 0, lines[at].trimmingCharacters(in: .whitespaces).isEmpty,
            lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty
        {
            lines.remove(at: at)
        }
        let result = lines.joined(separator: "\n")
        _ = try parse(result)
        return (result, absolute(match.project.path))
    }

    /// The config with the project at `path` named `name`, or going back to
    /// its folder's name when `name` is nil: its `name` line replaced,
    /// added after `path`, or taken out.
    public static func renaming(
        path: String, to name: String?, in text: String,
        base: String = FileManager.default.currentDirectoryPath
    ) throws -> String {
        var lines = text.components(separatedBy: "\n")
        let full = absolute(path, base: base)
        guard let block = projectBlocks(in: lines).first(where: { absolute($0.project.path, base: base) == full }) else {
            throw Problem.notFound(path)
        }
        func key(_ line: String) -> String? {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return nil }
            return trimmed[..<equals].trimmingCharacters(in: .whitespaces)
        }
        let body = block.lines.dropFirst()
        let named = body.first { key(lines[$0]) == "name" }
        if let name {
            let line = "name = \(quote(name))"
            if let named {
                lines[named] = line
            } else {
                lines.insert(line, at: (body.first { key(lines[$0]) == "path" } ?? block.lines.lowerBound) + 1)
            }
        } else if let named {
            lines.remove(at: named)
        }
        let result = lines.joined(separator: "\n")
        _ = try parse(result)
        return result
    }

    /// The config with a top-level string setting set to `value`: the
    /// line replaced where it is, or added before the first table.
    public static func setting(_ key: String, to value: String, in text: String) throws -> String {
        var lines = text.components(separatedBy: "\n")
        let firstTable = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[") } ?? lines.count
        let line = "\(key) = \(quote(value))"
        if let index = lines[..<firstTable].firstIndex(where: {
            let trimmed = $0.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix(key) && trimmed.dropFirst(key.count).trimmingCharacters(in: .whitespaces).hasPrefix("=")
        }) {
            lines[index] = line
        } else if firstTable < lines.count {
            lines.insert(contentsOf: [line, ""], at: firstTable)
        } else {
            if lines.last == "" { lines.removeLast() }
            lines.append(line)
            lines.append("")
        }
        let result = lines.joined(separator: "\n")
        _ = try parse(result)
        return result
    }

    struct Block {
        var lines: Range<Int>
        var project: Project
    }

    struct Project: Decodable {
        var path: String
        var name: String?
    }

    /// Each `[[project]]` table: from its header to the next table, less
    /// the comments and blank lines just before that table, which belong
    /// to what follows.
    static func projectBlocks(in lines: [String]) -> [Block] {
        let headers = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("[") }
        var blocks: [Block] = []
        for (n, start) in headers.enumerated() {
            let header = lines[start].trimmingCharacters(in: .whitespaces)
            guard header.hasPrefix("[[project]]") else { continue }
            var end = n + 1 < headers.count ? headers[n + 1] : lines.count
            if n + 1 < headers.count {
                while end - 1 > start {
                    let line = lines[end - 1].trimmingCharacters(in: .whitespaces)
                    guard line.isEmpty || line.hasPrefix("#") else { break }
                    end -= 1
                }
            }
            let body = lines[(start + 1)..<end].joined(separator: "\n")
            guard let project = try? TOMLDecoder().decode(Project.self, from: Data(body.utf8)) else { continue }
            blocks.append(Block(lines: start..<end, project: project))
        }
        return blocks
    }

    private static func parse(_ text: String) throws -> Config {
        do {
            return try Config.parse(Data(text.utf8))
        } catch {
            throw Problem.wouldBreak("\(error)")
        }
    }

    /// A TOML basic string.
    static func quote(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// Replaces the file in one step, keeping its permissions (a new file
    /// is private to the user).
    public static func save(_ text: String, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        let mode = (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) ?? 0o600
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        try Data(text.utf8).write(to: temporary)
        do {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: temporary.path)
            guard rename(temporary.path, url.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
