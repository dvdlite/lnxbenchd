import Foundation

/// Servers listening under lnxbenchd's tabs: dev servers, previews and the
/// like that an agent (or you, in its terminal) started. After upstream's
/// `PortScanner`, which uses lsof; this reads `/proc` instead.
///
/// A listening process belongs to a tab by `BENCH_TAB_ID` in its
/// environment, which every tab starts with and programs inherit, or else
/// by being a descendant of the tab's pane (tabs started before lnxbenchd
/// set the variable). Claude Code's own port in every session is left out,
/// as upstream does.
enum DevServers {
    static let environmentKey = "BENCH_TAB_ID"

    /// Listening TCP ports by tab, given each tab's pane process.
    static func scan(panes: [UUID: Int32], proc: String = "/proc") -> [UUID: [Int]] {
        let listening = listeningSockets(proc: proc)
        guard !listening.isEmpty, !panes.isEmpty else { return [:] }
        let byPane = Dictionary(panes.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        let parents = parentPIDs(proc: proc)
        var byTab: [UUID: Set<Int>] = [:]
        for pid in parents.keys {
            guard let tab = tab(of: pid, byPane: byPane, parents: parents, proc: proc) else { continue }
            let ports = sockets(of: pid, proc: proc).compactMap { listening[$0] }
            guard !ports.isEmpty, !isAgent(pid, proc: proc) else { continue }
            byTab[tab, default: []].formUnion(ports)
        }
        return byTab.mapValues { $0.sorted() }
    }

    /// The tab a process was started from, if any.
    static func tab(of pid: Int32, byPane: [Int32: UUID], parents: [Int32: Int32], proc: String) -> UUID? {
        if let value = environment(of: pid, proc: proc)[environmentKey], let id = UUID(uuidString: value) {
            return byPane.values.contains(id) ? id : nil
        }
        var current: Int32? = pid
        var steps = 0
        while let at = current, at > 1, steps < 64 {
            if let tab = byPane[at] { return tab }
            current = parents[at]
            steps += 1
        }
        return nil
    }

    /// Listening TCP sockets, IPv4 and IPv6: inode to port.
    static func listeningSockets(proc: String) -> [UInt64: Int] {
        var result: [UInt64: Int] = [:]
        for file in ["net/tcp", "net/tcp6"] {
            guard let bytes = readAll("\(proc)/\(file)") else { continue }
            result.merge(parseTCP(String(decoding: bytes, as: UTF8.self)), uniquingKeysWith: { first, _ in first })
        }
        return result
    }

    /// `/proc/net/tcp`'s table: "sl local_address rem_address st … inode".
    /// State 0A is LISTEN; the port is the hex after the local address's colon.
    static func parseTCP(_ text: String) -> [UInt64: Int] {
        var result: [UInt64: Int] = [:]
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count > 9, fields[3] == "0A", let colon = fields[1].lastIndex(of: ":"),
                let port = Int(fields[1][fields[1].index(after: colon)...], radix: 16), let inode = UInt64(fields[9]), inode != 0
            else { continue }
            result[inode] = port
        }
        return result
    }

    /// Every process this user can see, with its parent.
    static func parentPIDs(proc: String) -> [Int32: Int32] {
        var result: [Int32: Int32] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: proc)) ?? [] {
            guard let pid = Int32(name), let stat = readAll("\(proc)/\(name)/stat"),
                let parent = parentPID(fromStat: String(decoding: stat, as: UTF8.self))
            else { continue }
            result[pid] = parent
        }
        return result
    }

    /// The fourth field of `/proc/<pid>/stat`, after the command's name in
    /// parentheses (which can hold spaces and parentheses itself).
    static func parentPID(fromStat stat: String) -> Int32? {
        guard let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        return fields.count > 1 ? Int32(fields[1]) : nil
    }

    static func environment(of pid: Int32, proc: String) -> [String: String] {
        guard let bytes = readAll("\(proc)/\(pid)/environ") else { return [:] }
        var result: [String: String] = [:]
        for entry in bytes.split(separator: 0) {
            let text = String(decoding: entry, as: UTF8.self)
            guard let equals = text.firstIndex(of: "=") else { continue }
            result[String(text[..<equals])] = String(text[text.index(after: equals)...])
        }
        return result
    }

    /// A `/proc` file's bytes, read to its end. Plain bytes rather than
    /// Data: procfs files say they're empty until read, and
    /// `String(decoding:)` on a Data slice can trap on Linux
    /// ("initialize overlapping range").
    static func readAll(_ path: String) -> [UInt8]? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            bytes.append(contentsOf: chunk[..<count])
        }
        return bytes
    }

    /// The socket inodes a process has open.
    static func sockets(of pid: Int32, proc: String) -> [UInt64] {
        let folder = "\(proc)/\(pid)/fd"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).compactMap { fd in
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "\(folder)/\(fd)"),
                target.hasPrefix("socket:["), target.hasSuffix("]")
            else { return nil }
            return UInt64(target.dropFirst(8).dropLast())
        }
    }

    /// Claude Code itself, which listens on a port of its own in every session.
    static func isAgent(_ pid: Int32, proc: String) -> Bool {
        guard let bytes = readAll("\(proc)/\(pid)/cmdline"), let first = bytes.split(separator: 0).first else { return false }
        return String(decoding: first, as: UTF8.self).split(separator: "/").last == "claude"
    }
}
