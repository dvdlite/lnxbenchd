import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// The pages Claude published, found in a project's transcripts.
struct ArtifactLibraryTests {
    @Test func publishesAreFoundNewestFirstWithTheBestTitle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-artifacts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = "/srv/example"
        let folder = SessionHistory.folder(forProject: project, claudeHome: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func use(_ id: String, _ input: String, at: String) -> String {
            #"{"timestamp":"\#(at)","message":{"role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"Artifact","input":\#(input)}]}}"#
        }
        func result(_ id: String, _ text: String, at: String) -> String {
            #"{"timestamp":"\#(at)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"\#(text)"}]}}"#
        }
        let lines = [
            #"{"type":"user","timestamp":"2026-12-01T10:00:00.000Z","message":{"role":"user","content":"Make a chart page"}}"#,
            use("t1", #"{"title":"Sales chart","file_path":"/tmp/chart.html"}"#, at: "2026-12-01T10:01:00.000Z"),
            result(
                "t1", #"Published chart.html at https://claude.ai/artifact/abc123 (Version 1, version id 99) Icon: \"chart\""#,
                at: "2026-12-01T10:01:05.000Z"),
            use("t2", #"{"file_path":"/tmp/chart.html","url":"https://claude.ai/artifact/abc123"}"#, at: "2026-12-02T09:00:00.000Z"),
            result(
                "t2", #"Published chart.html at https://claude.ai/artifact/abc123 (Version 2, version id 100)"#,
                at: "2026-12-02T09:00:05.000Z"),
            use("t3", #"{"title":"Notes"}"#, at: "2026-12-01T12:00:00.000Z"),
            result(
                "t3", #"Published notes.html at https://claude.ai/artifact/def456 (Version 1, version id 7)"#,
                at: "2026-12-01T12:00:05.000Z"),
            // A publish that failed isn't a page.
            use("t4", #"{"title":"Broken"}"#, at: "2026-12-03T12:00:00.000Z"),
            #"{"timestamp":"2026-12-03T12:00:01.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t4","is_error":true,"content":"Published nothing at https://claude.ai/artifact/zzz999"}]}}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("s1.jsonl"), atomically: true, encoding: .utf8)

        let links = ArtifactLibrary.load(path: project, claudeHome: root)
        #expect(links.map(\.url) == ["https://claude.ai/artifact/abc123", "https://claude.ai/artifact/def456"])
        #expect(links.map(\.title) == ["Sales chart", "Notes"])
        #expect(links.first?.version == 2)
        #expect(links.first?.icon == "chart")
        #expect(links.first?.sessionID == "s1")
    }
}
