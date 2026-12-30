#!/usr/bin/env python3
"""A stand-in for Claude Code in lnxbenchd's tests, so they cost no plan usage.

Runs the hooks from `--settings` the way Claude Code does (each command in
/bin/sh with the event's JSON on stdin), writes a transcript in Claude's
format, and draws a message box. What it does with a message:

- "exit": ends the session
- containing "ask": asks permission to run a command; Return allows, Escape denies
- containing "question": asks a two-option question; 1 or 2 answers
- containing "slow": works until Escape interrupts it
- containing "agent": runs a subagent (its files in <session>/subagents/)
- Shift-Tab steps the mode line through manual, accept edits, plan, auto
- while it works, a message is queued; Up in the empty box takes the queue
  back to edit, Backspace deletes, Ctrl+Return sends the queue now
- anything else: answers "You said: <message>"

Transcripts go where Claude Code keeps them, in a Claude folder next to the
state directory (`<state>/../claude/projects/<folder>/<session>.jsonl`), so
lnxbenchd finds them as past sessions. `--resume <id>` carries one on.
`--model` and `--effort` are noted in fake-launches.jsonl beside them.
"""
import datetime, json, os, re, select, subprocess, sys, termios, tty, uuid

args = sys.argv[1:]
settings = {}
status_line = None
prompt = None
resume = None
launch = {}
while args:
    arg = args.pop(0)
    if arg == "--settings":
        with open(args.pop(0)) as f:
            loaded = json.load(f)
            settings = loaded.get("hooks", {})
            status_line = loaded.get("statusLine", {}).get("command")
    elif arg == "--resume":
        resume = args.pop(0)
    elif arg in ("--model", "--effort"):
        launch[arg[2:]] = args.pop(0)
    elif not arg.startswith("-"):
        prompt = arg

session = resume or str(uuid.uuid4())
state_file = os.environ.get("BENCH_STATE_FILE", "/tmp/fake-claude-state")
state_dir = os.path.dirname(os.path.dirname(state_file))
mangled = "".join(c if c.isascii() and c.isalnum() else "-" for c in os.getcwd())
folder = os.path.join(os.path.dirname(state_dir), "claude", "projects", mangled)
if launch:
    # What it was started on, for tests, beside its transcripts.
    with open(os.path.join(os.path.dirname(state_dir), "fake-launches.jsonl"), "a") as f:
        f.write(json.dumps(dict(launch, cwd=os.getcwd())) + "\n")
os.makedirs(folder, exist_ok=True)
transcript = os.path.join(folder, session + ".jsonl")
if resume and not os.path.exists(transcript):
    print("No conversation found with session ID: " + resume)
    sys.exit(1)
open(transcript, "a").close()
parent = None


def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def fire(event, payload, matched=""):
    payload = dict(payload, hook_event_name=event, session_id=session, transcript_path=transcript, cwd=os.getcwd())
    for group in settings.get(event, []):
        matcher = group.get("matcher")
        if matcher and not re.fullmatch(matcher, matched):
            continue
        for hook in group.get("hooks", []):
            subprocess.run(["/bin/sh", "-c", hook["command"]], input=json.dumps(payload).encode(),
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def write(entry):
    global parent
    entry.update(uuid=str(uuid.uuid4()), parentUuid=parent, timestamp=now(), sessionId=session, cwd=os.getcwd(), isSidechain=False)
    parent = entry["uuid"]
    with open(transcript, "a") as f:
        f.write(json.dumps(entry) + "\n")


def say(text):
    write({"type": "assistant", "message": {"role": "assistant", "model": "claude-fake-1", "id": "msg_" + uuid.uuid4().hex,
                                            "type": "message", "content": [{"type": "text", "text": text}],
                                            "usage": {"input_tokens": 1200, "cache_read_input_tokens": 800, "output_tokens": 34}}})


modes = ["⏸ manual mode on", "⏵⏵ accept edits on", "⏸ plan mode on", "⏵⏵ auto mode on"]
mode = 0
last_note = ""
line = ""
queue = []


def draw(note=None):
    global last_note
    if note is not None:
        last_note = note
    rule = "─" * 60
    box = line if line or not queue else "Press up to edit queued messages"
    box = "\n  ".join(box.split("\n"))
    sys.stdout.write("\033[2J\033[H" + (last_note + "\n\n" if last_note else "") + rule + "\n❯ " + box + "\n" + rule
                     + "\n  " + modes[mode] + " (shift+tab to cycle)\n")
    sys.stdout.flush()


def finish(text):
    say(text)
    fire("Stop", {"stop_hook_active": False})
    if status_line:
        # As Claude Code does after a reply: the status line gets the plan's usage.
        status = {"session_id": session, "model": {"id": "claude-fake-1"},
                  "rate_limits": {"five_hour": {"used_percentage": 12.5, "resets_at": 1795000000},
                                  "seven_day": {"used_percentage": 40, "resets_at": 1795500000}}}
        subprocess.run(["/bin/sh", "-c", status_line], input=json.dumps(status).encode(), stdout=subprocess.DEVNULL)
    draw("● " + text)


pending = None
notice_options = ["Apply (all models)", "Apply (Haiku only)", "Keep 1M"]
notice_cursor = 0


def draw_notice(cursor):
    global notice_cursor
    notice_cursor = cursor
    out = "\033[2J\033[H● Noted.\n\n" + "─" * 60 + "\n  Autocompact now defaults to 400k tokens\n\n  Auto will now compact sooner.\n\n"
    for i, label in enumerate(notice_options):
        out += ("  ❯ " if i == cursor else "    ") + label + "\n"
    out += "\n  enter to confirm · esc to close\n"
    sys.stdout.write(out)
    sys.stdout.flush()


def draw_panel():
    # As Claude Code's panels (/mcp, /config): a rule of ▔, the name under
    # it with its tabs, and no message box until Escape.
    sys.stdout.write("\033[2J\033[H" + "▔" * 60 + "\n  Settings  Status   Config\n\n  Current week  4% used\n\n  esc to close\n")
    sys.stdout.flush()


def handle(text):
    global pending
    if text == "/panel":
        # A built-in command: no hook, nothing in the transcript.
        pending = "panel"
        draw_panel()
        return
    if text == "exit":
        fire("SessionEnd", {"reason": "prompt_input_exit"}, "prompt_input_exit")
        sys.exit(0)
    fire("UserPromptSubmit", {"prompt": text})
    write({"type": "user", "message": {"role": "user", "content": text}})
    # What it does is up to the first line's words, so what follows (like
    # an automation's note about not stopping to ask) doesn't count.
    words = text.split("\n")[0]
    if "ask" in words:
        tool = {"tool_name": "Bash", "tool_input": {"command": "touch made-by-fake", "description": "Make a file"}}
        fire("PreToolUse", tool, "Bash")
        fire("Notification", {"message": "Claude needs your permission to use Bash", "notification_type": "permission_prompt"},
             "permission_prompt")
        pending = "permission"
        draw("Bash command\n\n  touch made-by-fake\n\nDo you want to proceed?\n❯ 1. Yes\n  2. No")
    elif "question" in words:
        tool = {"tool_name": "AskUserQuestion", "tool_input": {"questions": [
            {"question": "Pick a colour", "header": "Colour", "multiSelect": False,
             "options": [{"label": "Red", "description": "Warm"}, {"label": "Blue", "description": "Cool"}]}]}}
        fire("PreToolUse", tool, "AskUserQuestion")
        pending = "question"
        draw("Pick a colour\n❯ 1. Red\n  2. Blue")
    elif "agent" in words:
        folder = os.path.join(transcript[:-len(".jsonl")], "subagents")
        os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, "agent-fake1.meta.json"), "w") as f:
            json.dump({"toolUseId": "toolu_fake1", "description": "Look around", "agentType": "Explore", "finished": True}, f)
        with open(os.path.join(folder, "agent-fake1.jsonl"), "w") as f:
            f.write(json.dumps({"type": "assistant", "timestamp": now(), "message": {"role": "assistant", "content": [
                {"type": "tool_use", "name": "Bash", "input": {"command": "ls", "description": "List files"}}]}}) + "\n")
        fire("SubagentStop", {"agent_id": "fake1"})
        finish("The agent looked around.")
    elif "notice" in words:
        # As Claude Code 2.1.358 did: a notice after the turn, in place of
        # the message box, with its hints in lower case.
        finish("Noted.")
        pending = "notice"
        draw_notice(0)
    elif "slow" in words:
        pending = "working"
        draw("✻ Working…")
    else:
        finish("You said: " + text)


def startup_picker():
    """A question before the session starts and before any hook, when the
    folder has a `.fake-startup` file: "trust" draws Claude Code's trust
    question, anything else a numbered picker it doesn't know. Up and Down
    move, Return picks; the pick goes in `.fake-startup-answer`."""
    try:
        with open(".fake-startup") as f:
            kind = f.read().strip()
    except OSError:
        return
    if kind == "trust":
        heading = [" Accessing workspace:", "", " " + os.getcwd(), "",
                   " Quick safety check: Is this a project you created or one you trust?", "",
                   " Claude Code'll be able to read, edit, and execute files here.", "", " Security guide", ""]
        options = [("No, exit", None), ("Yes, I trust this folder", None)]
    else:
        heading = [" Pick a colour for the fake", "", " It only asks once.", ""]
        options = [("1. Red", "Warm"), ("2. Green", None), ("3. Blue", "Cool")]
    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    tty.setcbreak(fd)
    cursor = 0
    try:
        while True:
            out = "\033[2J\033[H" + "─" * 60 + "\r\n" + "\r\n".join(heading) + "\r\n"
            for i, (label, description) in enumerate(options):
                out += (" ❯ " if i == cursor else "   ") + label + "\r\n"
                if description:
                    out += "      " + description + "\r\n"
            out += "\r\n Enter to confirm · Esc to cancel"
            sys.stdout.write(out)
            sys.stdout.flush()
            key = os.read(fd, 1).decode(errors="replace")
            rest = ""
            if key == "\x1b":
                while select.select([fd], [], [], 0.05)[0]:
                    rest += os.read(fd, 1).decode(errors="replace")
            if rest == "[B":
                cursor = min(cursor + 1, len(options) - 1)
            elif rest == "[A":
                cursor = max(cursor - 1, 0)
            elif key in "\r\n":
                break
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)
    with open(".fake-startup-answer", "w") as f:
        f.write(options[cursor][0])
    if options[cursor][0] == "No, exit":
        sys.exit(0)
    sys.stdout.write("\033[2J\033[H")


startup_picker()
# The title, and modified keys (Ctrl+Return) as their own sequences.
sys.stdout.write("\033]0;✳ Claude Code\007\033[>4;1m\033[?2004h")
source = "resume" if resume else "startup"
fire("SessionStart", {"source": source, "model": "claude-fake-1"}, source)
draw("")
if prompt:
    handle(prompt)

fd = sys.stdin.fileno()
saved = termios.tcgetattr(fd)
tty.setcbreak(fd)

def queue_op(operation, content=None):
    entry = {"type": "queue-operation", "operation": operation, "timestamp": now(), "sessionId": session}
    if content is not None:
        entry["content"] = content
    with open(transcript, "a") as f:
        f.write(json.dumps(entry) + "\n")


def sequence():
    """The rest of a key sequence after ESC, or "" for Escape itself."""
    text = ""
    while select.select([fd], [], [], 0.05)[0]:
        text += os.read(fd, 1).decode(errors="replace")
        if text and (text[-1].isalpha() or text[-1] == "~"):
            break
    return text


try:
    while True:
        key = os.read(fd, 1).decode(errors="replace")
        if not key:
            break
        rest = sequence() if key == "\x1b" else ""
        if rest == "[200~":  # a bracketed paste: line breaks are text
            pasted = b""
            while not pasted.endswith(b"\x1b[201~"):
                pasted += os.read(fd, 1)
            line += pasted[:-6].decode(errors="replace").replace("\r", "\n")
            continue
        if rest == "[Z":  # Shift-Tab
            mode = (mode + 1) % len(modes)
            draw()
            continue
        if pending == "notice" and rest in ("[A", "[B"):
            draw_notice(max(0, min(len(notice_options) - 1, notice_cursor + (1 if rest == "[B" else -1))))
            continue
        if rest == "[A" and not line and queue:  # Up: the queue back to edit
            queue_op("popAll")
            line, queue = "\n".join(queue), []
            draw()
            continue
        if rest == "[27;5;13~" and pending == "working" and queue:  # Ctrl+Return: send now
            for text in queue:
                queue_op("dequeue")
                write({"type": "user", "message": {"role": "user", "content": text}})
            sent, queue, pending = " / ".join(queue), [], None
            finish("Read now: " + sent)
            continue
        if rest:
            continue
        if key == "\x7f":
            line = line[:-1]
            draw()
            continue
        if pending == "panel":
            # Keys go to the panel, not the message box.
            if key == "\x1b":
                pending = None
                draw()
            continue
        if key == "\x1b":
            if pending == "permission":
                pending = None
                finish("Denied.")
            elif pending == "working":
                pending = None
                # As Claude Code does: a note in the transcript, no hook.
                write({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user]"}]}})
                draw("Interrupted")
            continue
        if pending == "notice" and key in "\r\n":
            pending = None
            with open(".fake-notice-answer", "w") as f:
                f.write(notice_options[notice_cursor])
            draw()
            continue
        if pending == "permission" and key in "\r\n":
            pending = None
            fire("PostToolUse", {"tool_name": "Bash", "tool_input": {"command": "touch made-by-fake"}}, "Bash")
            finish("Ran it.")
            continue
        if pending == "question" and key in "12":
            pending = None
            fire("PostToolUse", {"tool_name": "AskUserQuestion", "tool_input": {}}, "AskUserQuestion")
            finish("You picked %s." % key)
            continue
        if key in "\r\n":
            if line and pending == "working":
                queue.append(line)
                queue_op("enqueue", line)
                line = ""
                draw()
            elif line:
                text, line = line, ""
                handle(text)
        else:
            line += key
finally:
    termios.tcsetattr(fd, termios.TCSADRAIN, saved)
