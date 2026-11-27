import BenchCore
import Foundation
import Testing
@testable import BenchServer

struct ImagePreviewTests {
    static func picture(_ spec: String, size: String) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-preview-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await Subprocess.run(["magick", "-size", size, spec, file.path]).status == 0)
        return try Data(contentsOf: file)
    }

    @Test func bigPicturesGoAsSmallerCopies() async throws {
        let big = try await Self.picture("plasma:", size: "1200x900")
        #expect(big.count > ImagePreviews.smallEnough)
        let previews = ImagePreviews()
        let image = TranscriptImage(id: "abcdef12-0000/0", mediaType: "image/png", data: big)
        let preview = await previews.preview(of: image)
        #expect(preview.isPreview)
        #expect(preview.mediaType == "image/webp")
        #expect(preview.data.count < big.count * 3 / 4)
        // The whole picture's size, so the row takes its shape at once.
        #expect(preview.width == 1200 && preview.height == 900)
        let whole = await previews.full(id: image.id, transcriptPaths: [])
        #expect(whole?.data == big && whole?.isPreview == false)
    }

    @Test func smallPicturesGoAsTheyAre() async throws {
        let small = try await Self.picture("xc:red", size: "40x30")
        let preview = await ImagePreviews().preview(of: TranscriptImage(id: "abcdef12-0001/0", mediaType: "image/png", data: small))
        #expect(!preview.isPreview && preview.data == small)
        #expect(preview.width == 40 && preview.height == 30)
    }

    @Test func aWholePictureIsFoundAgainInItsTranscript() async throws {
        let big = try await Self.picture("plasma:", size: "1200x900")
        let entry: [String: Any] = [
            "type": "user", "uuid": "1d2c3b4a-5e6f-4a1b-8c9d-0e1f2a3b4c5d", "timestamp": "2026-11-25T10:00:00.000Z",
            "message": [
                "role": "user",
                "content": [
                    ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": big.base64EncodedString()]],
                    ["type": "text", "text": "look"],
                ],
            ],
        ]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-preview-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let line = try JSONSerialization.data(withJSONObject: entry)
        try (Data("{\"type\":\"summary\"}\n".utf8) + line + Data("\n".utf8)).write(to: file)
        let parsed = ClaudeTranscriptFormat().messages(in: line, options: .init())
        let id = try #require(parsed.flatMap(\.images).first?.id)
        // A fresh cache, as after a restart: read back from the file.
        let found = await ImagePreviews().full(id: id, transcriptPaths: [file.path])
        #expect(found?.data == big)
        #expect(await ImagePreviews().full(id: "nope-nope/0", transcriptPaths: [file.path]) == nil)
    }
}
