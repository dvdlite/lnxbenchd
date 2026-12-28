import BenchCore
import Foundation

// Excerpts from upstream's Bench/Agents/AgentProvider.swift
// (`AgentHookCommands`, `shellQuote`), Bench/Agents/Claude/ClaudeProvider.swift
// (`hooks`, `ignoringSubagentsDuringPicker`, `statusLineCommand`, `settings`,
// `userStatusLine`) and Bench/Agents/Claude/ClaudePlanLimits.swift
// (`statusLimits`). See UPSTREAM.md for what was left out.

/// The shell commands Workbench's hooks are made of. Every agent that
/// supports hooks runs them the same way (a command, with the event's
/// JSON on its input), so a provider only decides which of its events
/// run which of these.
enum AgentHookCommands {
    static func command(_ script: String) -> [String: Any] { ["type": "command", "command": script] }

    /// Records the tab's state. Written via a temp file and a rename so
    /// Workbench never reads a half-written file.
    static func writeState(_ state: AgentState) -> [String: Any] {
        command(#"if [ -n "$BENCH_STATE_FILE" ]; then printf '\#(state.rawValue)' > "$BENCH_STATE_FILE.$$.tmp" && mv -f "$BENCH_STATE_FILE.$$.tmp" "$BENCH_STATE_FILE"; fi"#)
    }

    /// Back to working once a tool finishes, unless the tab is waiting on
    /// permission for a different command. An agent that runs several
    /// commands at once finishes the ones that need no permission while
    /// one is still asking, and that one has to stay on screen. The
    /// command being asked about is in the saved permission event; a
    /// finished tool whose event has the same command is the one allowed.
    nonisolated(unsafe) static let workingAfterTool = command(#"if [ -n "$BENCH_STATE_FILE" ]; then e=$(cat); q="$BENCH_STATE_FILE.question.json"; if [ "$(cat "$BENCH_STATE_FILE" 2>/dev/null)" = waiting ] && [ -f "$q" ]; then c=$(sed -nE 's/.*"tool_input":\{"command":("([^"\\]|\\.)*").*/\1/p' "$q" | head -n 1); case "$e" in *"\"command\":$c"*) ;; *) exit 0 ;; esac; fi; printf 'working' > "$BENCH_STATE_FILE.$$.tmp" && mv -f "$BENCH_STATE_FILE.$$.tmp" "$BENCH_STATE_FILE"; fi"#)

    /// Saves the event's JSON as `<tab id>.<event>.json`, via a temp file
    /// and a rename like `writeState`.
    static func saveEvent(_ event: String) -> [String: Any] {
        command(#"if [ -n "$BENCH_STATE_FILE" ]; then cat > "$BENCH_STATE_FILE.\#(event).$$.tmp" && mv -f "$BENCH_STATE_FILE.\#(event).$$.tmp" "$BENCH_STATE_FILE.\#(event).json"; fi"#)
    }

    /// Records the session that just started as the tab's own.
    nonisolated(unsafe) static let recordSession = command(#"if [ -n "$BENCH_SESSION_FILE" ]; then cat > "$BENCH_SESSION_FILE"; fi"#)
    /// Forgets the tab's session, once you've ended it yourself.
    nonisolated(unsafe) static let forgetSession = command(#"if [ -n "$BENCH_SESSION_FILE" ]; then rm -f "$BENCH_SESSION_FILE"; fi"#)
    /// Clears the tab's state when the agent exits.
    nonisolated(unsafe) static let clearState = command(#"if [ -n "$BENCH_STATE_FILE" ]; then rm -f "$BENCH_STATE_FILE"; fi"#)
}

/// Single quotes keep the shell from touching anything inside.
func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
}

enum ClaudeHooks {
    /// Subagents run the tab's hooks too, and keep working in the
    /// background while Claude asks you something. Their tool calls would
    /// replace the question's tool file and mark the tab working, and the
    /// chat view would drop the question. So a subagent's call (Claude Code
    /// adds `agent_id` only for those) does nothing while the tab waits on
    /// a question or a plan approval.
    private static func ignoringSubagentsDuringPicker(_ hook: [String: Any]) -> [String: Any] {
        guard let command = hook["command"] as? String else { return hook }
        var wrapped = hook
        wrapped["command"] = #"input=$(cat); case "$input" in *'"agent_id":'*) if [ "$(cat "$BENCH_STATE_FILE" 2>/dev/null)" = waiting ] && grep -Eq '"tool_name": *"(AskUserQuestion|ExitPlanMode)"' "$BENCH_STATE_FILE.tool.json" 2>/dev/null; then exit 0; fi ;; esac; printf '%s' "$input" | { "#
            + command + "; }"
        return wrapped
    }

    /// Claude Code hands its status line command the plan's 5-hour and
    /// weekly usage. This one saves that (only when it has the numbers),
    /// then runs your own status line, if you have one, so the terminal
    /// looks the same as it does without Bench.
    static let statusLineCommand =
        #"input=$(cat); case "$input" in *'"rate_limits"'*) if [ -n "$BENCH_STATUS_FILE" ]; then f="$BENCH_STATUS_FILE.d/$PPID"; new="{\"rate_limits\"${input##*\"rate_limits\"}"; old=; [ -f "$f" ] && read -r old < "$f"; if [ "$new" != "$old" ]; then mkdir -p "$BENCH_STATUS_FILE.d" && printf '%s' "$new" > "$f.tmp" && mv -f "$f.tmp" "$f"; fi; fi ;; esac; if [ -n "$BENCH_USER_STATUS_LINE" ]; then printf '%s' "$input" | /bin/bash -c "$BENCH_USER_STATUS_LINE"; fi"#

    /// Bench's settings for a Claude tab: its hooks, plus a status line
    /// that keeps the user's own padding.
    static func settings(userStatusLine: [String: Any]?) -> [String: Any] {
        var settings = hooks
        var statusLine: [String: Any] = ["type": "command", "command": statusLineCommand]
        if let padding = userStatusLine?["padding"] { statusLine["padding"] = padding }
        settings["statusLine"] = statusLine
        return settings
    }

    /// The status line Claude would use in `folder` without Bench: the
    /// project's local settings, then the project's, then the account's.
    /// lnxbenchd: one Claude folder, passed in.
    static func userStatusLine(in folder: String, home: URL) -> [String: Any]? {
        let project = URL(fileURLWithPath: folder).appendingPathComponent(".claude")
        let files = [project.appendingPathComponent("settings.local.json"),
                     project.appendingPathComponent("settings.json"),
                     home.appendingPathComponent("settings.json")]
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let statusLine = json["statusLine"] as? [String: Any] else { continue }
            return statusLine
        }
        return nil
    }

    /// The 5-hour and weekly limits from what the status line saved.
    /// From upstream's `ClaudePlanLimits.statusLimits`.
    static func statusLimits(_ limits: [String: Any]) -> [PlanLimit] {
        func limit(_ key: String) -> (Double, Date?)? {
            guard let entry = limits[key] as? [String: Any],
                  let percent = (entry["used_percentage"] as? NSNumber)?.doubleValue else { return nil }
            let reset = (entry["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            return (percent, reset)
        }
        var result: [PlanLimit] = []
        if let (percent, reset) = limit("five_hour") {
            result.append(PlanLimit(id: "five_hour", name: "5 hours", shortName: "5h", percent: percent,
                                    resetsAt: reset, window: PlanLimit.fiveHours))
        }
        if let (percent, reset) = limit("seven_day") {
            result.append(PlanLimit(id: "seven_day", name: "This week", shortName: "Week", percent: percent,
                                    resetsAt: reset, window: PlanLimit.week))
        }
        return result
    }

    private typealias Hook = AgentHookCommands

    private static let askFiles = #"d=$(dirname "$BENCH_STATE_FILE"); n="$(basename "$BENCH_STATE_FILE").ask-*.json""#
    private static let toolUseID = #"id=$(printf '%s' "$e" | sed -nE 's/.*"tool_use_id": *"([A-Za-z0-9_-]+)".*/\1/p' | head -n 1)"#
    nonisolated(unsafe) static let saveAsk = Hook.command(#"if [ -n "$BENCH_STATE_FILE" ]; then e=$(cat); "# + toolUseID
        + #"; if [ -n "$id" ]; then f="$BENCH_STATE_FILE.ask-$id.json"; printf '%s' "$e" > "$f.$$.tmp" && mv -f "$f.$$.tmp" "$f"; fi; fi"#)
    nonisolated(unsafe) static let forgetAsks = Hook.command(#"if [ -n "$BENCH_STATE_FILE" ]; then "# + askFiles
        + #"; find "$d" -maxdepth 1 -name "$n" -delete 2>/dev/null; fi; exit 0"#)
    nonisolated(unsafe) static let workingUnlessAsking = Hook.command(#"if [ -n "$BENCH_STATE_FILE" ]; then e=$(cat); "# + toolUseID
        + #"; if [ -n "$id" ]; then rm -f "$BENCH_STATE_FILE.ask-$id.json"; fi; "# + askFiles
        + #"; s=working; if [ -n "$(find "$d" -maxdepth 1 -name "$n" 2>/dev/null | head -n 1)" ]; then s=waiting; fi; printf '%s' "$s" > "$BENCH_STATE_FILE.$$.tmp" && mv -f "$BENCH_STATE_FILE.$$.tmp" "$BENCH_STATE_FILE"; fi"#)

    // lnxbenchd: the `commandsChanged` hook (about the `bench` command, which
    // lnxbenchd doesn't have), the PreModelSwitch hook, the status line and
    // `diskAccessHint` (macOS's Full Disk Access) are left out.
    nonisolated(unsafe) static let hooks: [String: Any] = [
        "hooks": [
            "SessionStart": [[
                "hooks": [Hook.recordSession,
                          // Also tells the state watcher, for the model and
                          // the new transcript after /clear.
                          Hook.saveEvent("start"), forgetAsks],
            ]],
            "SessionEnd": [[
                "matcher": "prompt_input_exit|logout",
                "hooks": [Hook.forgetSession],
            ], [
                "hooks": [Hook.clearState],
            ]],
            "UserPromptSubmit": [["hooks": [Hook.writeState(.working), Hook.saveEvent("prompt"), forgetAsks]]],
            // Runs before each tool, including before asking permission for it.
            "PreToolUse": [["hooks": [ignoringSubagentsDuringPicker(Hook.saveEvent("tool"))]], [
                // These put a picker on screen without a Notification, so
                // mark the tab as waiting for you right away.
                "matcher": "AskUserQuestion|ExitPlanMode",
                "hooks": [Hook.writeState(.waiting)],
            ], [
                "matcher": "AskUserQuestion",
                "hooks": [saveAsk],
            ]],
            // Runs after each tool, including right after you approve one.
            "PostToolUse": [["hooks": [ignoringSubagentsDuringPicker(workingUnlessAsking)]]],
            "PostToolUseFailure": [[
                // A question that failed is off screen too.
                "matcher": "AskUserQuestion",
                "hooks": [workingUnlessAsking],
            ]],
            "Notification": [[
                "matcher": "permission_prompt|elicitation_dialog",
                "hooks": [Hook.writeState(.waiting), Hook.saveEvent("question")],
            ]],
            "Stop": [["hooks": [Hook.writeState(.done), Hook.saveEvent("stop"), forgetAsks]]],
            // The turn ended on an error from the API: the sign-in ran out,
            // a rate limit, the service is down. Stop doesn't run then,
            // and Claude's last message is the error, so it reads as a
            // finished turn that says what went wrong.
            "StopFailure": [["hooks": [Hook.writeState(.done), Hook.saveEvent("stop"), forgetAsks]]],
            // You stopped it, or denied a tool, so it's your turn again.
            // Stop doesn't run then. Claude Code before 2.1.335 has no such
            // event; for those, the transcript's note of it is watched for
            // (see TerminalManager.checkForInterrupts).
            "Interrupt": [["hooks": [Hook.writeState(.done), forgetAsks]]],
            // Wakes Bench up to see that a subagent finished.
            "SubagentStop": [["hooks": [Hook.saveEvent("agent")]]],
            // Runs right after the model changes, however it happened, so
            // the chat view shows the new one without waiting for a reply.
            // Prints nothing: what it prints would reach Claude.
            "PostModelSwitch": [["hooks": [Hook.saveEvent("model")]]],
            // Summarizing the conversation to make room, and done with it.
            "PreCompact": [["hooks": [Hook.saveEvent("compact")]]],
            "PostCompact": [["hooks": [Hook.saveEvent("compacted")]]],
        ],
    ]
}
