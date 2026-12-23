import BenchCore
import Foundation

/// Smaller copies of the pictures in a conversation, for the wire to a
/// phone, and the whole pictures for when it asks for one. After upstream's
/// `ImagePreviews` (Bench/Companion/ImagePreviews.swift): the same sizes
/// and rules, with ImageMagick in place of ImageIO, and WebP in place of
/// HEIC (which ImageMagick here can read but not write). `find` is
/// upstream's, unchanged but for the transcript format.
actor ImagePreviews {
    /// The long side of a preview, in pixels.
    static let previewPixels = 1024
    /// A picture already smaller than this goes as it is.
    static let smallEnough = 160 << 10

    /// Whole pictures and finished previews by id, each within a budget
    /// of bytes; the oldest go first.
    private var wholes = Cache(limit: 32 << 20)
    private var previews = Cache(limit: 48 << 20)

    struct Cache {
        let limit: Int
        private var items: [String: TranscriptImage] = [:]
        private var order: [String] = []
        private var bytes = 0

        init(limit: Int) { self.limit = limit }

        subscript(id: String) -> TranscriptImage? { items[id] }

        mutating func insert(_ image: TranscriptImage, for id: String) {
            if let old = items[id] { bytes -= old.data.count; order.removeAll { $0 == id } }
            items[id] = image
            order.append(id)
            bytes += image.data.count
            while bytes > limit, let oldest = order.first {
                order.removeFirst()
                bytes -= items.removeValue(forKey: oldest)?.data.count ?? 0
            }
        }
    }

    /// The messages with each picture replaced by its preview.
    func shrink(_ messages: [TranscriptMessage]) async -> [TranscriptMessage] {
        var result = messages
        for m in result.indices {
            for i in result[m].images.indices where !result[m].images[i].isPreview {
                result[m].images[i] = await preview(of: result[m].images[i])
            }
        }
        return result
    }

    /// A picture's preview, made now if it hasn't been. Keeps the whole
    /// picture for `full(id:)` either way.
    func preview(of image: TranscriptImage) async -> TranscriptImage {
        if image.isPreview { return image }
        if let done = previews[image.id] { return done }
        let made = await Self.shrink(image)
        var whole = image
        whole.width = made.width
        whole.height = made.height
        wholes.insert(whole, for: image.id)
        previews.insert(made, for: image.id)
        return made
    }

    /// The whole picture, from what went through here or, failing that,
    /// read again from one of the transcripts given.
    func full(id: String, transcriptPaths: [String]) -> TranscriptImage? {
        if let whole = wholes[id] { return whole }
        for path in transcriptPaths {
            if let found = Self.find(id: id, in: path) {
                wholes.insert(found, for: id)
                return found
            }
        }
        return nil
    }

    // MARK: Making previews

    private static func shrink(_ image: TranscriptImage) async -> TranscriptImage {
        var result = image
        let size = await Subprocess.run(["magick", "identify", "-format", "%w %h\\n", "-[0]"], input: image.data)
        let numbers = size.output.split(separator: "\n").first?.split(separator: " ").compactMap { Int($0) } ?? []
        guard size.status == 0, numbers.count == 2 else { return result }
        result.width = numbers[0]
        result.height = numbers[1]
        if image.data.count <= smallEnough, max(numbers[0], numbers[1]) <= previewPixels * 2 { return result }
        let converted = await Subprocess.run(
            [
                "magick", "-[0]", "-auto-orient", "-resize", "\(previewPixels)x\(previewPixels)>",
                "-quality", "70", "webp:-",
            ], input: image.data)
        // Only worth it when the copy is meaningfully smaller.
        guard converted.status == 0, !converted.data.isEmpty, converted.data.count < image.data.count * 3 / 4 else { return result }
        result.data = converted.data
        result.mediaType = "image/webp"
        result.isPreview = true
        return result
    }

    // MARK: Reading a picture back

    /// Reads the transcript line the picture came from. Image ids start
    /// with the line's uuid, which the file holds exactly once.
    private static func find(id: String, in path: String) -> TranscriptImage? {
        guard let uuid = id.split(separator: "/").first, uuid.count >= 8,
            let handle = FileHandle(forReadingAtPath: path)
        else { return nil }
        defer { try? handle.close() }
        let needle = Data(uuid.utf8)
        let format = ClaudeTranscriptFormat()
        var carry = Data()
        while let chunk = try? handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            var data = carry + chunk
            // Finish at a line end, and keep the rest for the next round.
            if let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) {
                carry = Data(data[data.index(after: lastNewline)...])
                data = Data(data[...lastNewline])
            } else {
                carry = data
                continue
            }
            guard data.range(of: needle) != nil else { continue }
            for line in data.split(separator: UInt8(ascii: "\n")) where line.range(of: needle) != nil {
                var messages = format.messages(in: Data(line), options: .init(keepsResults: true))
                MarkdownImages.attach(&messages, transcript: path)
                if let found = messages.lazy.flatMap(\.images).first(where: { $0.id == id }) { return found }
            }
        }
        if carry.range(of: needle) != nil {
            var messages = format.messages(in: carry, options: .init(keepsResults: true))
            MarkdownImages.attach(&messages, transcript: path)
            return messages.lazy.flatMap(\.images).first { $0.id == id }
        }
        return nil
    }
}
