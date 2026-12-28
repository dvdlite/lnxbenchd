import BenchCore
import Foundation

// Excerpt from upstream's Bench/Terminal/AgentStateWatcher.swift: `AgentState`,
// `AgentDetails`, and the reading of the state folder. The folder watch,
// notifications and recaps are left out; `StateReader.read(folder:)` is
// called on lnxbenchd's own tick. See UPSTREAM.md.

/// What Claude reports through Bench's hooks.
enum AgentState: String, Sendable {
    case working, waiting, done
}

/// What a Claude tab is up to, from Bench's hooks. Feeds the Overview.
struct AgentDetails: Equatable, Sendable {
    var state: AgentState?
    /// Your latest prompt, and when you sent it.
    var prompt: String?
    var promptAt: Date?
    /// The tool it's running or about to run, in words ("Editing Theme.swift"),
    /// and its raw name ("Edit").
    /// Shell commands read as the command itself here, so you can see what
    /// you're allowing; `plainAction` says the same in plain words.
    var action: String?
    var plainAction: String?
    /// The whole shell command, for the card that asks whether to run it.
    var command: String?
    var toolName: String?
    /// What kind of tool that is, if it's one of the known kinds.
    var tool: ToolKind? { ToolKind(name: toolName) }
    /// Its permission question, while it waits ("Claude needs your permission to use Bash").
    var question: String?
    var questionAt: Date?
    /// "permission_prompt" for an allow-or-deny question.
    var questionKind: String?
    /// The tool a permission event asked about, when the event says.
    var askedTool: AskedTool?

    struct AskedTool: Equatable, Sendable {
        var name: String
        var action: String
        var plainAction: String?
        var command: String?
    }
    /// The start of its final message, once it stops.
    var summary: String?
    /// More of that message as it was written, Markdown and line breaks
    /// kept, for places that draw it. nil when `summary` is a recap.
    var closing: String?
    var stoppedAt: Date?
    /// The session's transcript, from whichever hook reported last.
    var transcriptPath: String?
    /// The questions of its last AskUserQuestion call, and when it was made.
    var askedQuestions: [CompanionQuestion]?
    /// The oldest AskUserQuestion call not answered yet, when Claude made
    /// several at once. That's the one on screen; `askedQuestions` holds
    /// the newest.
    var pendingQuestions: [CompanionQuestion]?
    var toolAt: Date?
    /// When Claude Code last started and finished compacting.
    var compactAt: Date?
    var compactedAt: Date?
    /// The model the session started with, like "claude-opus-5-5". Missing
    /// when it resumed an older conversation.
    var startModel: String?
    /// When Claude Code last started or resumed in the tab.
    var startedAt: Date?
    /// The model Claude last switched to, like "claude-fable-5-1", from
    /// the PostModelSwitch hook. Newer than anything in the transcript.
    var switchedModel: String?

    /// The multiple-choice questions on screen, while it waits on them.
    var questions: [CompanionQuestion]? {
        guard state == .waiting, tool == .question, let asked = pendingQuestions ?? askedQuestions, !asked.isEmpty else { return nil }
        return asked
    }

    /// True between compacting starting and finishing. Anything Claude
    /// does afterward also means it's over, in case the finish was missed.
    var isCompacting: Bool {
        guard let compactAt else { return false }
        let later = [compactedAt, toolAt, stoppedAt, questionAt].compactMap { $0 }
        return !later.contains { $0 >= compactAt } && Date().timeIntervalSince(compactAt) < 15 * 60
    }

    /// True when Claude is asking to run a tool, where Return means "Yes"
    /// and Escape means "No". Its multiple-choice questions and plan
    /// approvals use the same keys for other things, so they're left out.
    var isAllowOrDeny: Bool {
        guard state == .waiting else { return false }
        if let questionKind, questionKind != "permission_prompt" { return false }
        return tool != .question && tool != .planApproval
    }
}

/// Reads the state folder the hooks write: one word per tab in
/// `<tab id>`, and each event's JSON in `<tab id>.<event>.json`.
final class StateReader: @unchecked Sendable {
    /// Final-message summaries by transcript path and stop time, so a
    /// transcript is only read once per finish.
    private var summaryCache: [String: (start: String, closing: String)] = [:]
    private let lock = NSLock()

    /// The PreToolUse hook saves everything Claude passes to a tool,
    /// including whole file contents for edits and writes. Bench only needs
    /// a short description, so it rewrites the file keeping short strings.
    /// Only rewrites when that changes something, so it can't loop.
    /// How much of a shell command is kept. Long enough for any command
    /// someone would read before allowing it.
    private static let commandLimit = 8000

    private static func trimToolFile(_ file: URL, json: [String: Any]) {
        let limit = 500
        let input = json["tool_input"] as? [String: Any] ?? [:]
        var kept: [String: String] = [:]
        let bulky: Set<String> = ["content", "old_string", "new_string", "new_source"]
        for (key, value) in input where !bulky.contains(key) {
            // A command is shown whole before you allow it, so it keeps
            // far more than a description needs.
            if let text = value as? String { kept[key] = String(text.prefix(key == "command" ? commandLimit : limit)) }
        }
        // Questions are small and the phone needs all of them to answer.
        let questions = ToolKind(name: json["tool_name"] as? String) == .question ? input["questions"] : nil
        var trimmedInput: [String: Any] = kept
        if let questions { trimmedInput["questions"] = questions }
        var trimmed: [String: Any] = ["tool_input": trimmedInput]
        for key in ["tool_name", "transcript_path", "session_id", "hook_event_name"] {
            if let value = json[key] { trimmed[key] = value }
        }
        guard kept.count + (questions == nil ? 0 : 1) != input.count || input.keys.contains(where: bulky.contains) || trimmed.count != json.count
            || kept.contains(where: { (input[$0.key] as? String)?.count != $0.value.count }),
              let data = try? JSONSerialization.data(withJSONObject: trimmed) else { return }
        try? data.write(to: file, options: .atomic)
    }

    func read(folder: URL) -> [UUID: AgentDetails] {
        lock.lock()
        defer { lock.unlock() }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var all: [UUID: AgentDetails] = [:]
        // After /clear the transcript changes, so use the newest file's path.
        var transcriptDates: [UUID: Date] = [:]
        // Unanswered AskUserQuestion calls, and when each was made.
        var asks: [UUID: [(at: Date, questions: [CompanionQuestion])]] = [:]
        for file in files {
            let name = file.lastPathComponent
            guard let id = UUID(uuidString: String(name.prefix(36))) else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            var details = all[id] ?? AgentDetails()
            if name.count == 36 {
                let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                details.state = AgentState(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines))
            } else if name.hasSuffix(".json"), let json = Self.json(file) {
                if let path = json["transcript_path"] as? String {
                    let newest = transcriptDates[id].map { (modified ?? .distantPast) >= $0 } ?? true
                    if newest {
                        details.transcriptPath = path
                        transcriptDates[id] = modified ?? .distantPast
                    }
                }
                let event = name.dropFirst(37).dropLast(5)
                if event.hasPrefix("ask-") {
                    if let questions = Self.questions(in: json) {
                        asks[id, default: []].append((modified ?? .distantPast, questions))
                    }
                }
                switch event {
                case "prompt":
                    details.prompt = (json["prompt"] as? String).map(Self.oneLine)
                    details.promptAt = modified
                case "tool":
                    Self.trimToolFile(file, json: json)
                    details.toolName = json["tool_name"] as? String
                    details.toolAt = modified
                    details.askedQuestions = Self.questions(in: json)
                    let tool = json["tool_name"] as? String ?? "", input = json["tool_input"] as? [String: Any] ?? [:]
                    details.action = ToolWording.literal(tool: tool, input: input)
                    details.command = ToolKind(name: tool) == .shell ? (input["command"] as? String).map { String($0.prefix(Self.commandLimit)) } : nil
                    details.plainAction = Self.describe(tool: tool, input: input)
                case "question":
                    // An agent that asks through a permission event of its
                    // own says what it wants in the tool's description.
                    details.question = json["message"] as? String
                        ?? (json["tool_input"] as? [String: Any])?["description"] as? String
                    details.questionAt = modified
                    details.questionKind = json["notification_type"] as? String
                    // Such an event names the tool itself. The last tool
                    // started may be another one, run alongside it.
                    if let tool = json["tool_name"] as? String, let input = json["tool_input"] as? [String: Any] {
                        details.askedTool = AgentDetails.AskedTool(
                            name: tool, action: ToolWording.literal(tool: tool, input: input), plainAction: Self.describe(tool: tool, input: input),
                            command: ToolKind(name: tool) == .shell ? (input["command"] as? String).map { String($0.prefix(Self.commandLimit)) } : nil)
                    }
                case "compact":
                    details.compactAt = modified
                case "compacted":
                    details.compactedAt = modified
                case "start":
                    details.startModel = json["model"] as? String
                    details.startedAt = modified
                case "model":
                    details.switchedModel = json["to_model"] as? String
                case "stop":
                    details.stoppedAt = modified
                    if let path = json["transcript_path"] as? String {
                        let key = "\(path)@\(modified?.timeIntervalSince1970 ?? 0)"
                        // lnxbenchd: no recaps, so how Claude's final message starts.
                        let said: (start: String, closing: String)
                        if let cached = summaryCache[key] {
                            said = cached
                        } else {
                            // Claude Code says what the final message was
                            // when it stops. Its transcript may not have
                            // that line yet, and reading it then gave the
                            // turn before's reply.
                            let stated = (json["last_assistant_message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                            let message = stated ?? Self.lastAssistantMessage(transcript: path) ?? ""
                            said = (MarkdownPlain.line(message, limit: 220), Self.closing(of: message))
                            // lnxbenchd: read from the transcript, it may still
                            // be the turn before's, so for a while after a
                            // stop it's read again each time, not kept.
                            if stated != nil || Date().timeIntervalSince(modified ?? .distantPast) > 30 { summaryCache[key] = said }
                        }
                        if !said.start.isEmpty {
                            details.summary = said.start
                            details.closing = said.closing
                        }
                    }
                default:
                    break
                }
            }
            all[id] = details
        }
        // The terminal shows Claude's questions in the order it asked them.
        // One saved before your latest prompt is left over from a turn
        // that ended without answering it.
        for (id, list) in asks {
            let promptAt = all[id]?.promptAt ?? .distantPast
            all[id]?.pendingQuestions = list.filter { $0.at >= promptAt }.min { $0.at < $1.at }?.questions
        }
        // Pickers don't send a Notification with words of their own (a
        // generic "needs your permission" can follow a few seconds later).
        for (id, details) in all where details.state == .waiting {
            if let asked = details.askedTool {
                all[id]?.toolName = asked.name
                all[id]?.action = asked.action
                all[id]?.command = asked.command
                all[id]?.plainAction = asked.plainAction
            }
            if let questions = details.questions {
                all[id]?.question = questions.count == 1 ? questions[0].question : "There are \(questions.count) questions for you."
            } else if details.tool == .planApproval {
                all[id]?.question = CompanionQuestion.planApprovalText
            }
        }
        return all
    }

    private static func json(_ file: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// AskUserQuestion's questions, from its PreToolUse event.
    private static func questions(in json: [String: Any]) -> [CompanionQuestion]? {
        guard ToolKind(name: json["tool_name"] as? String) == .question,
              let input = json["tool_input"] as? [String: Any],
              let list = input["questions"] as? [[String: Any]] else { return nil }
        return list.compactMap { item in
            guard let question = item["question"] as? String else { return nil }
            let options = (item["options"] as? [[String: Any]] ?? []).compactMap { option -> CompanionQuestion.Option? in
                guard let label = option["label"] as? String else { return nil }
                return CompanionQuestion.Option(label: label, description: option["description"] as? String,
                                               preview: option["preview"] as? String)
            }
            return CompanionQuestion(question: question, header: item["header"] as? String, options: options,
                                     multiSelect: item["multiSelect"] as? Bool ?? false)
        }
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// A tool call in a few words, like "Editing Theme.swift" or "Showing recent commits".
    static func describe(tool: String, input: [String: Any]) -> String {
        ToolWording.describe(tool: tool, input: input)
    }

    /// The first lines of Claude's final message, from the end of its transcript.
    static func lastAssistantText(transcript path: String) -> String? {
        guard let text = lastAssistantMessage(transcript: path) else { return nil }
        let trimmed = oneLine(text)
        return trimmed.count > 220 ? String(trimmed.prefix(219)) + "…" : trimmed
    }

    /// The opening of a message with its Markdown whole: more than the few
    /// lines anything shows, so what's drawn is cut by the view instead.
    static func closing(of message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 1200 ? String(trimmed.prefix(1199)) + "…" : trimmed
    }

    /// The agent's last message in a transcript, whole. From upstream's
    /// `ClaudeTranscripts.lastMessage(in:)`.
    static func lastAssistantMessage(transcript path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        // The last 256 KB is plenty to reach the final message.
        let end = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: end > 262_144 ? end - 262_144 : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  entry["type"] as? String == "assistant",
                  let message = entry["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { continue }
            let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n\n")
            if !text.isEmpty { return text }
        }
        return nil
    }
}
