import BenchCore
import Foundation

// Excerpt from upstream's Bench/Terminal/SessionHistory.swift, with the
// project folder rule from Bench/Agents/Claude/ClaudeTranscripts.swift.
// lnxbenchd: Claude's sessions only, under one Claude config folder (no
// accounts, no Codex); `readClaude`, `textInCutOffLine` and `prompt` are
// unchanged. See UPSTREAM.md.

/// A conversation from a project's past, read from the session files its
/// agent keeps.
struct PastSession: Identifiable, Hashable, Sendable {
    /// Claude's session id, which is also the transcript's file name.
    var id: String
    /// The name you gave it with /rename, or Claude's own short title.
    var title: String?
    var firstPrompt: String?
    var lastPrompt: String?
    var branch: String?
    var modified: Date
}

/// Finds and reads a project's past sessions.
enum SessionHistory {
    /// Claude Code keeps a project's transcripts in a folder named after its
    /// path, with every character that isn't a letter or digit turned into
    /// "-": `/Users/matt/Apps/Bench` is `-Users-matt-Apps-Bench`.
    static func folder(forProject path: String, claudeHome: URL) -> URL {
        let name = String(path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        return claudeHome.appendingPathComponent("projects", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    /// Where one of a project's sessions is kept, if it's there.
    static func file(ofSession id: String, projectPath: String, claudeHome: URL) -> URL? {
        // A session id is a file name in the project's folder, nothing more.
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        let file = folder(forProject: projectPath, claudeHome: claudeHome).appendingPathComponent("\(id).jsonl")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// The project's sessions, newest first. Ones where nothing was ever
    /// asked are left out.
    static func load(projectPath: String, claudeHome: URL) -> [PastSession] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder(forProject: projectPath, claudeHome: claudeHome),
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        var sessions: [PastSession] = []
        for file in files where file.pathExtension == "jsonl" {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modified = values?.contentModificationDate ?? .distantPast
            if let session = cache.session(for: file, modified: modified, size: values?.fileSize ?? 0) {
                sessions.append(session)
            }
        }
        return sessions.sorted { $0.modified > $1.modified }
    }

    /// Reads each transcript once per change. Only its start and end are
    /// read, since transcripts can run to many megabytes.
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (modified: Date, size: Int, session: PastSession?)] = [:]

        func session(for file: URL, modified: Date, size: Int) -> PastSession? {
            lock.lock()
            if let entry = entries[file.path], entry.modified == modified, entry.size == size {
                lock.unlock()
                return entry.session
            }
            lock.unlock()
            let session = SessionHistory.readClaude(file, modified: modified, size: size)
            lock.lock()
            entries[file.path] = (modified, size, session)
            lock.unlock()
            return session
        }
    }

    private static let cache = Cache()

    /// One of Claude Code's transcripts, as a past session.
    static func readClaude(_ file: URL, modified: Date, size: Int) -> PastSession? {
        guard let handle = FileHandle(forReadingAtPath: file.path) else { return nil }
        defer { try? handle.close() }
        let headSize = 96 * 1024, tailSize = 384 * 1024
        let head = (try? handle.read(upToCount: headSize)) ?? Data()
        var tail = Data()
        if size > headSize {
            try? handle.seek(toOffset: UInt64(max(headSize, size - tailSize)))
            tail = (try? handle.readToEnd()) ?? Data()
        }

        var session = PastSession(id: file.deletingPathExtension().lastPathComponent, modified: modified)
        var aiTitle: String?
        var customTitle: String?
        func scan(_ data: Data, isHead: Bool) {
            for line in data.split(separator: UInt8(ascii: "\n")) {
                guard let entry = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                    // A message with a pasted image can be cut off at the
                    // edge of what was read. Its text comes first, so try that.
                    if isHead, session.firstPrompt == nil, let prompt = textInCutOffLine(Data(line)) {
                        session.firstPrompt = prompt
                    }
                    continue
                }
                switch entry["type"] as? String {
                case "ai-title": aiTitle = entry["aiTitle"] as? String ?? aiTitle
                case "custom-title": customTitle = entry["customTitle"] as? String ?? customTitle
                case "user":
                    guard let prompt = prompt(in: entry) else { continue }
                    if session.firstPrompt == nil, isHead { session.firstPrompt = prompt }
                    session.lastPrompt = prompt
                default: break
                }
                // "HEAD" is what a folder that isn't on a branch reports.
                if let branch = entry["gitBranch"] as? String, !branch.isEmpty, branch != "HEAD" { session.branch = branch }
            }
        }
        scan(head, isHead: true)
        scan(tail, isHead: false)
        // A long first message can push the first prompt past the head.
        if session.firstPrompt == nil { session.firstPrompt = session.lastPrompt }
        guard session.firstPrompt != nil else { return nil }
        session.title = customTitle ?? aiTitle
        return session
    }

    /// The first text block of a user message whose line was cut off.
    private static func textInCutOffLine(_ line: Data) -> String? {
        let start = String(decoding: line.prefix(64 * 1024), as: UTF8.self)
        guard start.contains(#""type":"user""#),
              let match = start.firstMatch(of: /"type":"text","text":("(?:[^"\\]|\\.)*")/),
              let text = try? JSONSerialization.jsonObject(with: Data(match.1.utf8), options: .fragmentsAllowed) as? String
        else { return nil }
        return prompt(in: ["message": ["content": text]])
    }

    /// Text you typed, skipping tool results, slash command output and
    /// Claude Code's own notes.
    private static func prompt(in entry: [String: Any]) -> String? {
        guard entry["isMeta"] as? Bool != true, entry["isCompactSummary"] as? Bool != true,
              let message = entry["message"] as? [String: Any] else { return nil }
        let text: String
        if let string = message["content"] as? String {
            text = string
        } else if let blocks = message["content"] as? [[String: Any]] {
            guard !blocks.contains(where: { $0["type"] as? String == "tool_result" }) else { return nil }
            text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: " ")
        } else {
            return nil
        }
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !TranscriptParser.isClaudeCodeNote(line), !line.hasPrefix("Caveat:"), !line.hasPrefix("[Request interrupted"),
              !TranscriptParser.isFromTeammate(line) else { return nil }
        return line.count > 300 ? String(line.prefix(299)) + "…" : line
    }
}
