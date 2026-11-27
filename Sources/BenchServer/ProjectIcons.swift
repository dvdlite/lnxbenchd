// The finding and setting parts ported from upstream Workbench's
// Bench/Model/ProjectIcons.swift and the PNG step of
// Bench/Companion/CompanionSnapshots.swift (MIT, © 2026 Matt Birchler;
// Licenses/workbench.txt), at a8a4038. Changes: an actor instead of an
// observable class, no AppKit (image sizes read from file headers, PNGs
// made with ImageMagick), files replaced go to the freedesktop trash
// instead of the macOS one, and icons are looked for again every few
// seconds instead of when the app comes to the front.
// See Sources/BenchServer/Upstream/UPSTREAM.md.

import Foundation

/// Each project's sidebar icon, as the small PNG clients show. A project's
/// icon is `.bench/icon.png` in its folder (any common image format
/// works); that's the file "Ask an Agent to Set Icon" asks Claude to write.
/// Without one, an app icon or a web logo in the project is used.
public actor ProjectIcons {
    nonisolated static let folder = ".bench"
    nonisolated static let extensions = ["png", "jpg", "jpeg", "heic", "webp", "tiff", "gif", "icns", "svg", "pdf"]
    /// The side of the PNG sent to clients, as the Mac sends.
    static let side = 128
    /// Bigger PNGs are only sent shrunk, which needs ImageMagick.
    static let largestUnshrunk = 512 * 1024

    private struct Entry {
        var found: String?
        var stamp: String?
        var checked: Date
        var png: Data?
    }

    private var entries: [String: Entry] = [:]
    /// How long a look for a project's icon holds.
    let recheckAfter: TimeInterval

    public init(recheckAfter: TimeInterval = 10) {
        self.recheckAfter = recheckAfter
    }

    /// The icons for these projects, by id, leaving out those without one.
    public func icons(for projects: [(id: UUID, path: String)]) async -> [UUID: Data] {
        var result: [UUID: Data] = [:]
        for project in projects {
            if let png = await png(for: project.path) { result[project.id] = png }
        }
        return result
    }

    /// Whether the project's icon is one picked for it, in its `.bench` folder.
    public func hasCustomIcon(_ projectPath: String) async -> Bool {
        _ = await png(for: projectPath)
        return entries[projectPath]?.found?.contains("/\(Self.folder)/") == true
    }

    private func png(for path: String) async -> Data? {
        let now = Date.now
        if let entry = entries[path], now.timeIntervalSince(entry.checked) < recheckAfter { return entry.png }
        let found = await Task.detached(priority: .utility) { Self.findIcon(in: URL(fileURLWithPath: path)) }.value
        let stamp = found.map(Self.stamp(of:))
        if let entry = entries[path], entry.found == found?.path, entry.stamp == stamp {
            entries[path]?.checked = now
            return entry.png
        }
        let png = await found.asyncFlatMap { await Self.png(of: $0) }
        entries[path] = Entry(found: found?.path, stamp: stamp, checked: now, png: png)
        return png
    }

    // MARK: Setting

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    /// Saves an image sent from a client as the project's icon, putting
    /// the one it replaces in the trash.
    public func setIcon(data: Data, fileExtension: String?, projectPath: String) throws {
        let ext = fileExtension?.lowercased() ?? "png"
        guard Self.extensions.contains(ext), Self.looksLikeAnImage(data) else {
            throw Failure(description: "That isn't an image lnxbenchd can use as an icon.")
        }
        let folder = URL(fileURLWithPath: projectPath).appendingPathComponent(Self.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.removeIconFiles(in: folder)
        try data.write(to: folder.appendingPathComponent("icon.\(ext)"), options: .atomic)
        entries[projectPath] = nil
    }

    /// Puts the project's `.bench` icon in the trash, going back to the automatic one.
    public func resetIcon(projectPath: String) throws {
        try Self.removeIconFiles(in: URL(fileURLWithPath: projectPath).appendingPathComponent(Self.folder))
        entries[projectPath] = nil
    }

    private static func removeIconFiles(in folder: URL) throws {
        for ext in extensions {
            let url = folder.appendingPathComponent("icon.\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { try Trash.move(url) }
        }
    }

    /// The image formats an icon may be in, by their first bytes.
    static func looksLikeAnImage(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(64))
        func starts(_ bytes: [UInt8], at offset: Int = 0) -> Bool {
            head.count >= offset + bytes.count && Array(head[offset..<(offset + bytes.count)]) == bytes
        }
        if starts([0x89, 0x50, 0x4E, 0x47]) || starts([0xFF, 0xD8, 0xFF]) || starts(Array("GIF8".utf8)) { return true }
        if starts(Array("RIFF".utf8)) && starts(Array("WEBP".utf8), at: 8) { return true }
        if starts([0x49, 0x49, 0x2A, 0x00]) || starts([0x4D, 0x4D, 0x00, 0x2A]) { return true }  // TIFF
        if starts(Array("icns".utf8)) || starts(Array("%PDF".utf8)) || starts(Array("ftyp".utf8), at: 4) { return true }
        let text = String(decoding: data.prefix(1024), as: UTF8.self)
        return text.contains("<svg")
    }

    // MARK: Making the PNG

    /// A file's modification time and size, to tell when it changed.
    nonisolated static func stamp(of url: URL) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return "\((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)/\(attributes?[.size] as? Int ?? 0)"
    }

    /// The icon as a square PNG of `side` pixels, its shape kept on a
    /// clear background. Without ImageMagick, a PNG that's small enough
    /// goes as it is.
    static func png(of url: URL) async -> Data? {
        let shrunk = await Subprocess.run([
            "magick", url.path + "[0]", "-background", "none", "-resize", "\(side)x\(side)", "-gravity", "center",
            "-extent", "\(side)x\(side)", "png:-",
        ])
        if shrunk.status == 0, !shrunk.data.isEmpty { return shrunk.data }
        guard url.pathExtension.lowercased() == "png", let data = try? Data(contentsOf: url), data.count <= largestUnshrunk,
            data.starts(with: [0x89, 0x50, 0x4E, 0x47])
        else { return nil }
        return data
    }

    // MARK: Finding

    nonisolated static func findIcon(in root: URL) -> URL? {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(folder)
        for ext in extensions {
            let url = folder.appendingPathComponent("icon.\(ext)")
            if fm.fileExists(atPath: url.path) { return url }
        }
        return appIcon(in: root) ?? webIcon(in: root)
    }

    nonisolated private static let skippedFolders: Set<String> = [
        "node_modules", ".git", "DerivedData", "build", "Build", "Pods", "vendor", ".next", "dist",
        ".build", "versions", "Carthage", "Tests", "UITests",
    ]

    /// The largest image in an Xcode AppIcon set, a few folders deep.
    nonisolated static func appIcon(in root: URL) -> URL? {
        var best: (url: URL, pixels: Int)?
        var queue: [(URL, Int)] = [(root, 0)]
        let fm = FileManager.default
        while !queue.isEmpty {
            let (dir, depth) = queue.removeFirst()
            guard
                let items = try? fm.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            else { continue }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = item.lastPathComponent
                guard (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                if name.hasSuffix(".appiconset") {
                    for image in (try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)) ?? []
                    where ["png", "jpg", "jpeg"].contains(image.pathExtension.lowercased()) {
                        let pixels = ImageSize.width(of: image) ?? 0
                        if pixels > (best?.pixels ?? 0) { best = (image, pixels) }
                    }
                } else if depth < 4, !skippedFolders.contains(name), !name.hasSuffix(".xcodeproj"), !name.hasSuffix(".icon") {
                    queue.append((item, depth + 1))
                }
            }
            // Prefer the app's icon over a widget's, which sits deeper.
            if best != nil, queue.first.map({ $0.1 > depth }) == true { break }
        }
        return best?.url
    }

    /// Common web project icon spots.
    nonisolated static func webIcon(in root: URL) -> URL? {
        let folders = ["", "public", "static", "assets", "src/app", "app", "images"]
        let names = ["apple-touch-icon.png", "icon.png", "logo.png", "favicon.png", "logo.svg", "favicon.svg", "icon.svg"]
        for folder in folders {
            for name in names {
                let url = root.appendingPathComponent(folder).appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
        }
        return nil
    }
}

extension Optional {
    fileprivate func asyncFlatMap<U>(_ transform: (Wrapped) async -> U?) async -> U? {
        guard let self else { return nil }
        return await transform(self)
    }
}

/// An image's width from its file header, without decoding it.
enum ImageSize {
    static func width(of url: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 64 * 1024) else { return nil }
        return width(of: [UInt8](head))
    }

    static func width(of bytes: [UInt8]) -> Int? {
        func big(_ at: Int, _ count: Int) -> Int? {
            guard at + count <= bytes.count else { return nil }
            return bytes[at..<(at + count)].reduce(0) { $0 << 8 | Int($1) }
        }
        // PNG: the IHDR chunk comes first, width at byte 16.
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return big(16, 4) }
        // JPEG: the first start-of-frame segment holds the size.
        guard bytes.starts(with: [0xFF, 0xD8]) else { return nil }
        var at = 2
        while at + 4 <= bytes.count, bytes[at] == 0xFF {
            let marker = bytes[at + 1]
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) { return big(at + 7, 2) }
            guard let length = big(at + 2, 2) else { return nil }
            at += 2 + length
        }
        return nil
    }
}

/// The freedesktop.org trash in the user's home (`~/.local/share/Trash`),
/// so a replaced icon can be got back as on the Mac.
enum Trash {
    /// Where the trash is kept instead of the user's data folder (tests).
    static let dataHome = Shared<URL?>(nil)

    static func move(_ url: URL) throws {
        let base =
            dataHome.withLock { $0 }
            ?? ProcessInfo.processInfo.environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: Paths.home).appendingPathComponent(".local/share")
        let files = base.appendingPathComponent("Trash/files"), info = base.appendingPathComponent("Trash/info")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: info, withIntermediateDirectories: true)
        var name = url.lastPathComponent
        var n = 1
        while FileManager.default.fileExists(atPath: files.appendingPathComponent(name).path)
            || FileManager.default.fileExists(atPath: info.appendingPathComponent(name + ".trashinfo").path)
        {
            n += 1
            name = "\(url.deletingPathExtension().lastPathComponent) \(n).\(url.pathExtension)"
        }
        let date = ISO8601DateFormatter.string(
            from: .now, timeZone: .current, formatOptions: [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate])
        let path = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path
        try Data("[Trash Info]\nPath=\(path)\nDeletionDate=\(date)\n".utf8)
            .write(to: info.appendingPathComponent(name + ".trashinfo"))
        try FileManager.default.moveItem(at: url, to: files.appendingPathComponent(name))
    }
}
