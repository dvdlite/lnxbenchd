import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// `/btw` side questions, run against a stand-in for `claude -p` that
/// prints what the real one does.
@Suite(.serialized) struct SideQuestionRunTests {
    /// A folder with a transcript and a stand-in `claude` that answers in
    /// stream-json, or starts a tool call when asked to, or says nothing.
    struct Setup {
        let root: URL
        let transcript: String
        let claude: String
        let argumentsFile: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-btw-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            transcript = root.appendingPathComponent("abc-session.jsonl").path
            try "{}\n".write(toFile: transcript, atomically: true, encoding: .utf8)
            argumentsFile = root.appendingPathComponent("arguments")
            claude = root.appendingPathComponent("claude").path
            let script = """
                #!/bin/sh
                printf '%s\\n' "$@" > '\(argumentsFile.path)'
                for last; do :; done
                delta() { printf '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"%s"}}}\\n' "$1"; }
                case "$last" in
                  *"use a tool"*)
                    delta "Let me look."
                    printf '{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"Bash","input":{}}}}\\n'
                    sleep 5
                    printf 'touch made-by-tool\\n' ;;
                  *"say nothing"*) ;;
                  *)
                    delta "Five"
                    delta " files."
                    printf '{"type":"result","subtype":"success","is_error":false,"result":"Five files."}\\n' ;;
                esac
                """
            try script.write(toFile: claude, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude)
        }
    }

    func ask(_ text: String, _ setup: Setup, in questions: SideQuestions, tab: UUID) async throws -> SideQuestion {
        let problem = await questions.ask(
            text, id: UUID(), tabID: tab, transcript: setup.transcript, folder: setup.root.path, model: "claude-opus-5-5",
            running: nil, launch: ["/bin/sh", setup.claude])
        #expect(problem == nil)
        for _ in 0..<400 {
            if let question = await questions.question(in: tab), question.state != .asking { return question }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try #require(await questions.question(in: tab))
    }

    @Test func anAnswerComesBack() async throws {
        let setup = try Setup()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let questions = SideQuestions()
        let tab = UUID()
        let answered = try await ask("how many files?", setup, in: questions, tab: tab)
        #expect(answered.state == .answered)
        #expect(answered.answer == "Five files.")
        // The copy of the conversation is resumed, never saved, without hooks.
        let arguments = try String(contentsOf: setup.argumentsFile, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(arguments.starts(with: ["-p", "--resume", "abc-session", "--fork-session", "--no-session-persistence"]))
        #expect(arguments.contains(#"{"disableAllHooks":true}"#))
        #expect(arguments.contains("claude-opus-5-5"))
        await questions.dismiss(tabID: tab)
        #expect(await questions.question(in: tab) == nil)
    }

    @Test func aToolCallIsStoppedBeforeItRuns() async throws {
        let setup = try Setup()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let questions = SideQuestions()
        let answered = try await ask("please use a tool", setup, in: questions, tab: UUID())
        // What it said first is the answer; the tool never ran.
        #expect(answered.state == .answered)
        #expect(answered.answer == "Let me look.")
        try await Task.sleep(for: .seconds(1))
        #expect(!FileManager.default.fileExists(atPath: setup.root.appendingPathComponent("made-by-tool").path))
    }

    @Test func problemsAreSaid() async throws {
        let setup = try Setup()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let questions = SideQuestions()
        let silent = try await ask("say nothing", setup, in: questions, tab: UUID())
        #expect(silent.state == .failed)
        #expect(silent.problem == "Claude didn't say anything.")
        #expect(
            await questions.ask(
                "  ", id: UUID(), tabID: UUID(), transcript: setup.transcript, folder: setup.root.path, model: nil,
                running: nil, launch: ["/bin/sh", setup.claude]) == "Type a question after /btw.")
        #expect(
            await questions.ask(
                "hi", id: UUID(), tabID: UUID(), transcript: nil, folder: setup.root.path, model: nil,
                running: nil, launch: ["/bin/sh", setup.claude])
                == "Send Claude a message first. A side question is about the conversation so far.")
    }
}
