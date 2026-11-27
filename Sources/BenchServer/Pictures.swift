import BenchCore
import Foundation

/// Pictures sent with a message, saved as files whose paths are pasted
/// into Claude Code, which reads a picture in when its path is pasted
/// (shown as "[Image #1]"). After upstream's `AttachedPictures`
/// (Bench/Terminal/TerminalManager.swift), without Core Graphics: formats
/// are told by their first bytes, and others are converted with
/// ImageMagick when it's installed.
struct Pictures: Sendable {
    /// Private to the user, in lnxbenchd's state directory.
    let folder: URL

    enum Format: String {
        case png, jpg, gif, webp
    }

    /// The format Claude Code takes that the bytes are in, if any.
    static func format(of data: Data) -> Format? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpg }
        if bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8)) { return .gif }
        if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)), Array(bytes[8..<12]) == Array("WEBP".utf8) { return .webp }
        return nil
    }

    /// Writes each picture to a file and returns the files, in order.
    /// Data that isn't a picture (or can't be converted) is left out.
    func save(_ pictures: [Data]) async -> [URL] {
        guard !pictures.isEmpty else { return [] }
        try? StateDirectory.prepare(folder)
        clearOld()
        var files: [URL] = []
        for data in pictures {
            let name = "Attached image \(UUID().uuidString.prefix(8))"
            if let format = Self.format(of: data) {
                let file = folder.appendingPathComponent("\(name).\(format.rawValue)")
                if (try? data.write(to: file, options: .atomic)) != nil { files.append(file) }
            } else if let file = await convert(data, name: name) {
                files.append(file)
            }
        }
        return files
    }

    /// HEIC, TIFF and the like as PNG, with ImageMagick.
    private func convert(_ data: Data, name: String) async -> URL? {
        let source = folder.appendingPathComponent("\(name).original")
        let target = folder.appendingPathComponent("\(name).png")
        guard (try? data.write(to: source)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: source) }
        for tool in [["magick"], ["convert"]] {
            let result = await Subprocess.run(tool + [source.path + "[0]", target.path])
            if result.status == 0, let written = try? Data(contentsOf: target), Self.format(of: written) == .png { return target }
        }
        try? FileManager.default.removeItem(at: target)
        return nil
    }

    /// Claude Code reads a picture in when its path is pasted, so files
    /// from earlier messages aren't needed. A day's grace.
    private func clearOld() {
        let old = Date().addingTimeInterval(-24 * 60 * 60)
        let files =
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            if let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date < old {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}
