import BenchCore
import Foundation

/// A tab's terminal for another device to look at and type into
/// (`CompanionFeature.terminal`). Upstream's Mac reads and drives its
/// Ghostty view (`TerminalSurfaceView.screen`, `type`, `press`, `scroll`);
/// this does the same with tmux: `capture-pane` for the rows, `send-keys`
/// for keys, copy mode for scrolling back.
extension Tmux {
    /// What the tab's terminal shows: its rows as plain text, without the
    /// blanks at their ends, and the cursor. Scrolled back in copy mode,
    /// the rows there, and no cursor.
    func terminalScreen(_ tabID: UUID) async -> TerminalScreen? {
        let target = Self.name(tabID) + ":"
        let info = await run([
            "display-message", "-p", "-t", target,
            "#{pane_width} #{pane_height} #{cursor_x} #{cursor_y} #{pane_in_mode} #{scroll_position}",
        ])
        guard info.status == 0 else { return nil }
        let numbers = info.output.split(separator: " ").map { Int($0) }
        guard numbers.count >= 5, let width = numbers[0], let height = numbers[1], width > 0, height > 0 else { return nil }
        let scrolled = numbers[4] == 1 ? max(0, numbers.count > 5 ? numbers[5] ?? 0 : 0) : 0
        var capture = ["capture-pane", "-p", "-t", target]
        if scrolled > 0 { capture += ["-S", "-\(scrolled)", "-E", "\(height - 1 - scrolled)"] }
        let text = await run(capture)
        guard text.status == 0 else { return nil }
        // The bytes as they came: the trimmed output would lose blank rows
        // at the top and so move every row up.
        var rows = String(decoding: text.data, as: UTF8.self).components(separatedBy: "\n").map { row in
            var row = Substring(row)
            while row.last == " " { row.removeLast() }
            return String(row)
        }
        if rows.count > height { rows = Array(rows.prefix(height)) }
        rows += Array(repeating: "", count: height - rows.count)
        var cursor: TerminalScreen.Cursor?
        if scrolled == 0, let x = numbers[2], let y = numbers[3] {
            cursor = TerminalScreen.Cursor(row: max(0, min(height - 1, y)), column: max(0, min(width - 1, x)))
        }
        return TerminalScreen(columns: width, rows: rows, cursor: cursor)
    }

    /// Does what another device did in the terminal: types (a key at a
    /// time, so a picker sees keys), pastes, presses a key or scrolls.
    /// Keys that are the Mac's own shortcuts aren't passed on.
    func terminalInput(_ input: TerminalInput, in tabID: UUID) async {
        let target = Self.name(tabID) + ":"
        switch input {
        case .typed(let text):
            let keys = String(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }.map(Character.init))
            guard !keys.isEmpty else { return }
            await leaveScrollback(tabID)
            _ = await run(["send-keys", "-t", target, "-l", "--", keys])
        case .paste(let text):
            await leaveScrollback(tabID)
            _ = await paste(text, in: tabID)
        case .key(let key):
            guard let name = Self.tmuxName(of: key) else { return }
            await leaveScrollback(tabID)
            _ = await run(["send-keys", "-t", target, name])
        case .scroll(let lines):
            guard lines != 0 else { return }
            let count = String(min(abs(lines), 200))
            if lines > 0 {
                // -e: back out of copy mode on reaching the bottom again.
                _ = await run(["copy-mode", "-e", "-t", target])
                _ = await run(["send-keys", "-t", target, "-X", "-N", count, "scroll-up"])
            } else if await isScrolledBack(tabID) {
                _ = await run(["send-keys", "-t", target, "-X", "-N", count, "scroll-down"])
            }
        }
    }

    /// Back to the latest output, if scrolled back: once nobody on another
    /// device is looking, and before keys go to the program.
    func leaveScrollback(_ tabID: UUID) async {
        guard await isScrolledBack(tabID) else { return }
        _ = await run(["send-keys", "-t", Self.name(tabID) + ":", "-X", "cancel"])
    }

    private func isScrolledBack(_ tabID: UUID) async -> Bool {
        let mode = await run(["display-message", "-p", "-t", Self.name(tabID) + ":", "#{pane_in_mode}"])
        return mode.status == 0 && mode.output == "1"
    }

    /// The key as `tmux send-keys` names it, or nil for one that isn't the
    /// program's (`TerminalKey.isForProgram`). The Mac's Command shortcuts
    /// for editing a line become what a Linux terminal uses for them.
    static func tmuxName(of key: TerminalKey) -> String? {
        guard key.isForProgram else { return nil }
        switch key.key {
        case .character(let text):
            // Control and a letter or symbol; the only kind that's the program's.
            return "C-" + text.lowercased()
        case .named(let name):
            if key.command {
                switch name {
                case .left: return "Home"
                case .right: return "End"
                case .backspace: return "C-u"
                default: return nil
                }
            }
            if name == .tab, key.shift { return "BTab" }
            let base: String
            switch name {
            case .returnKey: base = "Enter"
            case .escape: base = "Escape"
            case .tab: base = "Tab"
            case .backspace: base = "BSpace"
            case .forwardDelete: base = "DC"
            case .up: base = "Up"
            case .down: base = "Down"
            case .left: base = "Left"
            case .right: base = "Right"
            case .home: base = "Home"
            case .end: base = "End"
            case .pageUp: base = "PPage"
            case .pageDown: base = "NPage"
            }
            return (key.control ? "C-" : "") + (key.option ? "M-" : "") + (key.shift ? "S-" : "") + base
        }
    }
}
