import BenchCore
import Foundation

// lnxbenchd: `DayReader` and `WaitLog` from upstream's
// `Bench/Model/DayActivity.swift`; `DayActivity` itself (the Mac's view
// state) is in `Day.swift` as lnxbenchd's own, on its projects and tabs.

/// Where to look for one project's (or worktree's) session files.
struct DaySource: Sendable {
    var id: UUID
    var path: String
}

/// Reads session files off the main thread, keeping its place in each so a
/// session being written is only read where it has grown.
actor DayReader {
    private struct FileState {
        var offset = 0
        var timeline = SessionTimeline()
    }

    private var files: [String: FileState] = [:]

    // lnxbenchd: Claude's transcripts only, in one Claude folder (`claudeHome`).
    func read(sources: [DaySource], claudeHome: URL, from: Date, to: Date, now: Date,
              live: [String: SessionLiveState], logged: [UUID: [DaySpan]]) -> [UUID: ProjectDay] {
        var result: [UUID: ProjectDay] = [:]
        var seen = Set<String>()
        for source in sources {
            var work: [DaySpan] = []
            var waits = logged[source.id] ?? []
            var day = ProjectDay(id: source.id)
            let folder = SessionHistory.folder(forProject: source.path, claudeHome: claudeHome)
            let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in found where file.pathExtension == "jsonl" {
                // A session with anything in the day was written to since it began.
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                guard let modified, modified >= from else { continue }
                // Folders with similar names can share session files
                // ("fix/menu" and "fix-menu"), which count once.
                guard seen.insert(file.path).inserted else { continue }
                let timeline = update(file, format: ClaudeTranscriptFormat())
                let session = timeline.day(from: from, to: to, now: now, live: live[file.path] ?? .unknown)
                work += session.work
                waits += session.waits
                day.finishes += session.finishes
                day.prompts += session.prompts
                day.linesAdded += session.linesAdded
                day.linesRemoved += session.linesRemoved
            }
            day.work = DayText.merged(work)
            day.waits = DayText.merged(waits.compactMap { $0.clipped(from: from, to: to) })
            day.finishes.sort { $0.at < $1.at }
            day.prompts.sort { $0.at < $1.at }
            if !day.isEmpty { result[source.id] = day }
        }
        // Today and yesterday are both asked for, by this Mac and by phones,
        // so files are kept until there are a great many.
        if files.count > 600 { files = files.filter { seen.contains($0.key) } }
        return result
    }

    /// Takes in the whole lines a file has gained.
    private func update(_ file: URL, format: any TranscriptFormat) -> SessionTimeline {
        var state = files[file.path] ?? FileState()
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return state.timeline }
        // Rewritten from the top: start over.
        if data.count < state.offset { state = FileState() }
        let options = TranscriptParser.Options(keepsResults: true, keepsTurnTimes: true)
        var lines: [Data] = []
        var consumed = state.offset
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var offset = state.offset
            while offset < raw.count {
                let start = base + offset
                guard let end = memchr(start, Int32(UInt8(ascii: "\n")), raw.count - offset) else { break }
                let length = UnsafeRawPointer(end) - start
                if length > 0 { lines.append(Data(bytes: start, count: length)) }
                offset += length + 1
                consumed = offset
            }
        }
        for line in lines {
            for message in format.messages(in: line, options: options) { state.timeline.take(message) }
        }
        state.offset = consumed
        files[file.path] = state
        return state.timeline
    }
}

/// When agents sat waiting on a permission prompt. Session files don't
/// record that (a command waiting to be allowed looks like one running), so
/// Workbench notes it as it happens and keeps a week of it.
// lnxbenchd: one per server, kept in the state directory, behind a lock.
final class WaitLog: @unchecked Sendable {
    private let lock = NSLock()

    nonisolated struct Entry: Codable, Sendable {
        var project: UUID
        var start: Date
        var end: Date
        var text: String?
    }

    private var entries: [Entry] = []
    private var open: [UUID: Entry] = [:]
    private var loaded = false
    private let file: URL?

    init(stateDirectory: URL?) {
        file = stateDirectory?.appendingPathComponent("wait-log.json")
    }

    private static let kept: TimeInterval = 8 * 86400

    /// Called with each report from a tab's hooks.
    func note(tab: UUID, project: UUID, details: AgentDetails?, now: Date = .now) {
        lock.lock()
        defer { lock.unlock() }
        if let details, details.state == .waiting, details.isAllowOrDeny {
            guard open[tab] == nil else { return }
            let start = min(details.questionAt ?? now, now)
            open[tab] = Entry(project: project, start: start, end: start, text: details.plainAction ?? details.action ?? details.question)
        } else if var entry = open.removeValue(forKey: tab) {
            entry.end = max(entry.start, now)
            // Answered at once: nothing was held up.
            guard entry.end.timeIntervalSince(entry.start) >= 5 else { return }
            load()
            entries.append(entry)
            entries.removeAll { now.timeIntervalSince($0.end) > Self.kept }
            save()
        }
    }

    /// The waits that ended in a range, by project. Ones still going come
    /// from the sessions themselves.
    func spans(from: Date, to: Date) -> [UUID: [DaySpan]] {
        lock.lock()
        defer { lock.unlock() }
        load()
        var result: [UUID: [DaySpan]] = [:]
        for entry in entries {
            guard let span = DaySpan(kind: .waiting, start: entry.start, end: entry.end, text: entry.text).clipped(from: from, to: to) else { continue }
            result[entry.project, default: []].append(span)
        }
        return result
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let file, let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        entries = (try? decoder.decode([Entry].self, from: data)) ?? []
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let file, let data = try? encoder.encode(entries) else { return }
        try? data.write(to: file, options: .atomic)
    }
}
