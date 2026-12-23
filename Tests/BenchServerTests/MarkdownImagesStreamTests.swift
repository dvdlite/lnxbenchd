import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// Pictures a reply names in Markdown, read from the agent's folder and
/// attached to the reply (after upstream's MarkdownImages).
struct MarkdownImagesStreamTests {
    /// A 1×1 PNG.
    static let png = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAwS2OUAAAAABJRU5ErkJggg==")!

    @Test func picturesAreKnownByTheirBytes() {
        #expect(MarkdownImages.mediaType(of: MarkdownImagesStreamTests.png) == "image/png")
        #expect(MarkdownImages.mediaType(of: Data([0xFF, 0xD8, 0xFF, 0xE0])) == "image/jpeg")
        #expect(MarkdownImages.mediaType(of: Data("RIFF\0\0\0\0WEBPVP8 ".utf8)) == "image/webp")
        #expect(MarkdownImages.mediaType(of: Data("\0\0\0\u{1C}ftypavif".utf8)) == "image/avif")
        #expect(MarkdownImages.mediaType(of: Data("<svg xmlns=".utf8)) == nil)
        #expect(MarkdownImages.mediaType(of: Data("-----BEGIN OPENSSH".utf8)) == nil)
    }

    @Test func aReplysPictureIsAttachedAndFoundAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-mdimages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("build"), withIntermediateDirectories: true)
        try MarkdownImagesStreamTests.png.write(to: folder.appendingPathComponent("build/shot one.png"))
        let transcript = root.appendingPathComponent("session.jsonl")
        let entry: [String: Any] = [
            "type": "assistant", "uuid": "a1b2c3d4-0000-4000-8000-000000000001", "cwd": folder.path,
            "timestamp": "2026-12-23T10:00:00.000Z", "sessionId": "s",
            "message": [
                "id": "msg_1", "role": "assistant", "model": "claude-opus-5-5",
                "content": [["type": "text", "text": "Done.\n\n![Before](<build/shot one.png>)\n\n![Web](https://example.com/a.png)"]],
            ],
        ]
        try (JSONSerialization.data(withJSONObject: entry) + Data("\n".utf8)).write(to: transcript)

        let opening = await TranscriptStreamer().opening(tabID: UUID(), path: transcript.path)
        let reply = try #require(opening.messages.first { $0.role == .assistant })
        // Only the file on this host; the web address stays a description.
        #expect(reply.images.count == 1)
        let image = try #require(reply.images.first)
        #expect(image.mediaType == "image/png")
        #expect(image.source == "build/shot one.png")
        #expect(image.data == MarkdownImagesStreamTests.png)

        // Asked for whole later, it's read again from the transcript.
        let found = await ImagePreviews().full(id: image.id, transcriptPaths: [transcript.path])
        #expect(found?.data == MarkdownImagesStreamTests.png)
    }
}
