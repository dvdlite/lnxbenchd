import BenchCore
import Foundation

/// What a model costs on the Claude API, in dollars per million tokens.
struct ModelPrice: Sendable {
    var input: Double
    var output: Double
    var cacheRead: Double
    /// Above this many prompt tokens a request costs `longFactor` times as
    /// much (Haiku 5.5 only).
    var longThreshold: Int?
    var longFactor: Double = 1

    // Cache writes cost 1.25x input for 5 minutes, 2x for an hour.
    var cacheWrite5m: Double { input * 1.25 }
    var cacheWrite1h: Double { input * 2 }

    /// First-party API prices, matched on the model id without its date.
    /// Order matters: longer names first, so "opus-5-5" wins over "opus-5".
    static let table: [(String, ModelPrice)] = [
        ("fable-5-2", ModelPrice(input: 8, output: 40, cacheRead: 0.2)),
        ("mythos-5-2", ModelPrice(input: 8, output: 40, cacheRead: 0.2)),
        ("fable-5-1", ModelPrice(input: 10, output: 50, cacheRead: 0.25)),
        ("mythos-5-1", ModelPrice(input: 10, output: 50, cacheRead: 0.25)),
        ("fable-5", ModelPrice(input: 10, output: 50, cacheRead: 1)),
        ("mythos-5", ModelPrice(input: 10, output: 50, cacheRead: 1)),
        ("opus-5-6", ModelPrice(input: 4, output: 20, cacheRead: 0.2)),
        ("opus-5-5", ModelPrice(input: 4, output: 20, cacheRead: 0.2)),
        ("opus-5", ModelPrice(input: 5, output: 25, cacheRead: 0.5)),
        ("opus-4-8", ModelPrice(input: 5, output: 25, cacheRead: 0.5)),
        ("opus-4-7", ModelPrice(input: 5, output: 25, cacheRead: 0.5)),
        ("opus-4-6", ModelPrice(input: 5, output: 25, cacheRead: 0.5)),
        ("opus-4-5", ModelPrice(input: 5, output: 25, cacheRead: 0.5)),
        ("opus-4", ModelPrice(input: 15, output: 75, cacheRead: 1.5)),
        ("sonnet-5-6", ModelPrice(input: 2, output: 10, cacheRead: 0.1)),
        ("sonnet-5-5", ModelPrice(input: 2, output: 10, cacheRead: 0.1)),
        ("sonnet-5", ModelPrice(input: 2, output: 10, cacheRead: 0.2)),
        ("sonnet-4", ModelPrice(input: 3, output: 15, cacheRead: 0.3)),
        ("sonnet-3", ModelPrice(input: 3, output: 15, cacheRead: 0.3)),
        ("haiku-5-5", ModelPrice(input: 0.1, output: 0.5, cacheRead: 0.01, longThreshold: 100_000, longFactor: 5)),
        ("haiku-4-5", ModelPrice(input: 1, output: 5, cacheRead: 0.1)),
        ("haiku-3-5", ModelPrice(input: 0.8, output: 4, cacheRead: 0.08)),
    ]

    /// Bump when prices change, so saved totals are counted again.
    static let version = 2

    static func price(for model: String) -> ModelPrice? {
        let id = model.lowercased()
        return table.first { id.contains($0.0) }?.1
    }
}

/// Tokens and estimated cost for some set of requests.
struct UsageTally: Codable, Sendable, Equatable {
    var requests = 0
    var input = 0
    var cacheWrite = 0
    var cacheRead = 0
    var output = 0
    /// At API prices. 0 for a model without a known price.
    var cost: Double = 0
    /// What the same requests would cost with no prompt caching.
    var uncachedCost: Double = 0

    var promptTokens: Int { input + cacheWrite + cacheRead }
    var totalTokens: Int { promptTokens + output }

    static func + (a: UsageTally, b: UsageTally) -> UsageTally {
        UsageTally(requests: a.requests + b.requests, input: a.input + b.input, cacheWrite: a.cacheWrite + b.cacheWrite,
                   cacheRead: a.cacheRead + b.cacheRead, output: a.output + b.output,
                   cost: a.cost + b.cost, uncachedCost: a.uncachedCost + b.uncachedCost)
    }
    static func += (a: inout UsageTally, b: UsageTally) { a = a + b }
}

/// One day's usage of one model in one folder.
struct UsageBucket: Codable, Sendable, Hashable {
    /// "2026-10-31", in local time.
    var day: String
    /// The model id without a date, like "claude-opus-5-5".
    var model: String
    /// The folder Claude ran in.
    var folder: String
}

/// Claude Code's token usage on this host, from its session transcripts,
/// priced at API rates, for the app's Usage page.
///
/// Each transcript is read once and boiled down to daily totals, which are
/// saved. Claude Code deletes old transcripts after a while; their totals
/// stay, so history here can outlast them.
// lnxbenchd: an actor over one Claude folder (`claudeHome`), its totals
// saved in the state directory; scanning, loading and saving as upstream's,
// without background calls (recaps and Brain Dump aren't offered) or the
// DEBUG report. `companionUsage` is from `CompanionExtras+Mac.swift`, and
// `ModelFamily` (its name only) from `UsageView.swift`.
actor UsageLedger {
    struct SavedFile: Codable, Sendable {
        var size: Int
        var modified: Double
        var entries: [Entry]
    }

    struct Entry: Codable, Sendable {
        var bucket: UsageBucket
        var tally: UsageTally
    }

    private struct Saved: Codable, Sendable {
        var version: Int
        var files: [String: SavedFile]
    }

    private(set) var buckets: [UsageBucket: UsageTally] = [:]
    private(set) var lastScan: Date?
    private var files: [String: SavedFile] = [:]
    private var loaded = false
    private let saveFile: URL?
    private let projects: URL

    init(stateDirectory: URL?, claudeHome: URL) {
        saveFile = stateDirectory?.appendingPathComponent("usage-ledger.json")
        projects = claudeHome.appendingPathComponent("projects", isDirectory: true)
    }

    /// Reads any transcripts that are new or changed since last time.
    func refresh() {
        if !loaded { load() }
        files = Self.scan(known: files, in: projects)
        rebuild()
        lastScan = .now
        save()
    }

    private func load() {
        loaded = true
        guard let saveFile, let data = try? Data(contentsOf: saveFile),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              saved.version == ModelPrice.version else { return }
        files = saved.files
        rebuild()
    }

    private func save() {
        guard let saveFile, let data = try? JSONEncoder().encode(Saved(version: ModelPrice.version, files: files)) else { return }
        try? data.write(to: saveFile, options: .atomic)
    }

    private func rebuild() {
        var all: [UsageBucket: UsageTally] = [:]
        for file in files.values {
            for entry in file.entries { all[entry.bucket, default: UsageTally()] += entry.tally }
        }
        buckets = all
    }

    private static func scan(known: [String: SavedFile], in projects: URL) -> [String: SavedFile] {
        var result = known
        guard let walker = FileManager.default.enumerator(at: projects,
                                                          includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return result }
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            if let old = known[url.path], old.size == size, old.modified == modified { continue }
            result[url.path] = SavedFile(size: size, modified: modified, entries: readClaude(url))
        }
        return result
    }

    /// Reads transcripts again unless that was done within `age` seconds.
    // lnxbenchd: the Mac's `refreshUsage(force:)` pacing, shared by every client.
    func refresh(ifOlderThan age: TimeInterval) {
        guard Date.now.timeIntervalSince(lastScan ?? .distantPast) > age else { return }
        refresh()
    }

    /// What everything since the start of `day` cost at API prices.
    func cost(since day: Date) -> Double {
        if !loaded { load() }
        let first = Self.dayFormatter.string(from: day)
        return buckets.reduce(0) { $1.key.day >= first ? $0 + $1.value.cost : $0 }
    }

    /// The Usage page as a client draws it: the last 30 days by day and
    /// model family, and the totals by model. Nil before the first scan.
    func companionUsage(now: Date = .now) -> CompanionUsage? {
        guard lastScan != nil, !buckets.isEmpty else { return nil }
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let today = calendar.startOfDay(for: now)
        let dayNames = (0..<30).reversed().map { formatter.string(from: calendar.date(byAdding: .day, value: -$0, to: today)!) }
        let inRange = Set(dayNames)

        var days: [String: CompanionUsage.Day] = [:]
        var models: [String: UsageTally] = [:]
        var total = UsageTally()
        for (bucket, tally) in buckets where inRange.contains(bucket.day) {
            let family = ModelFamily(model: bucket.model).name
            var day = days[bucket.day] ?? CompanionUsage.Day(day: bucket.day, cost: [:], tokens: 0)
            day.cost[family, default: 0] += tally.cost
            day.tokens += tally.totalTokens
            days[bucket.day] = day
            models[bucket.model, default: UsageTally()] += tally
            total += tally
        }
        let modelList = models.sorted { $0.value.cost > $1.value.cost }.map { id, tally in
            CompanionUsage.Model(name: ContextUsage.modelName(id), family: ModelFamily(model: id).name,
                                 cost: tally.cost, tokens: tally.totalTokens)
        }
        // lnxbenchd: how Claude Code is billed isn't known here, so neither paysPerToken nor provider is said.
        return CompanionUsage(days: dayNames.map { days[$0] ?? CompanionUsage.Day(day: $0, cost: [:], tokens: 0) },
                              models: modelList, cacheSavings: max(total.uncachedCost - total.cost, 0),
                              updated: lastScan ?? now)
    }

    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    /// One of Claude Code's transcripts' daily totals. A reply is written
    /// several times as it streams, so each message counts once.
    static func readClaude(_ url: URL) -> [Entry] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [] }
        var seen = Set<String>()
        var totals: [UsageBucket: UsageTally] = [:]
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Find lines with token usage by their bytes, and parse only those.
        let marker = Array("\"usage\"".utf8)
        var lines: [Data] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            let count = raw.count
            while offset < count {
                let start = base + offset
                let remaining = count - offset
                let length = memchr(start, Int32(UInt8(ascii: "\n")), remaining).map { UnsafeRawPointer($0) - start } ?? remaining
                // lnxbenchd: Linux's memmem takes a non-optional needle pointer.
                if marker.withUnsafeBytes({ needle in needle.baseAddress.flatMap { memmem(start, length, $0, marker.count) } }) != nil {
                    lines.append(Data(bytes: start, count: length))
                }
                offset += length + 1
            }
        }
        for line in lines {
            guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  entry["type"] as? String == "assistant",
                  let message = entry["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let rawModel = message["model"] as? String, rawModel.hasPrefix("claude") else { continue }
            let key = "\(message["id"] as? String ?? "")|\(entry["requestId"] as? String ?? "")"
            guard seen.insert(key).inserted else { continue }

            let date = (entry["timestamp"] as? String).flatMap { iso.date(from: $0) } ?? Date()
            let model = undatedModel(rawModel)
            let bucket = UsageBucket(day: dayFormatter.string(from: date), model: model, folder: entry["cwd"] as? String ?? "")
            totals[bucket, default: UsageTally()] += tally(usage: usage, model: model)
        }
        return totals.map { Entry(bucket: $0.key, tally: $0.value) }
    }

    private static func undatedModel(_ model: String) -> String {
        model.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
    }

    static func tally(usage: [String: Any], model: String) -> UsageTally {
        func int(_ value: Any?) -> Int { (value as? NSNumber)?.intValue ?? 0 }
        let input = int(usage["input_tokens"])
        let write = int(usage["cache_creation_input_tokens"])
        let read = int(usage["cache_read_input_tokens"])
        let output = int(usage["output_tokens"])
        var write1h = 0
        if let split = usage["cache_creation"] as? [String: Any] { write1h = int(split["ephemeral_1h_input_tokens"]) }
        let write5m = max(write - write1h, 0)

        var tally = UsageTally(requests: 1, input: input, cacheWrite: write, cacheRead: read, output: output)
        guard let price = ModelPrice.price(for: model) else { return tally }
        let prompt = input + write + read
        var factor = (price.longThreshold.map { prompt > $0 } ?? false) ? price.longFactor : 1
        // Fast mode costs twice as much.
        if usage["speed"] as? String == "fast" { factor *= 2 }
        let million = 1_000_000.0
        tally.cost = factor * (Double(input) * price.input + Double(write5m) * price.cacheWrite5m
            + Double(write1h) * price.cacheWrite1h + Double(read) * price.cacheRead + Double(output) * price.output) / million
        tally.uncachedCost = factor * (Double(prompt) * price.input + Double(output) * price.output) / million
        return tally
    }
}

/// Models grouped for the Usage page's chart.
enum ModelFamily: Int, CaseIterable, Hashable {
    case fable, opus, sonnet, haiku, other

    init(model: String) {
        let id = model.lowercased()
        self = if id.contains("fable") || id.contains("mythos") { .fable }
            else if id.contains("opus") { .opus }
            else if id.contains("sonnet") { .sonnet }
            else if id.contains("haiku") { .haiku }
            else { .other }
    }

    var name: String {
        switch self {
        case .fable: "Fable"
        case .opus: "Opus"
        case .sonnet: "Sonnet"
        case .haiku: "Haiku"
        case .other: "Other"
        }
    }
}
