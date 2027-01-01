# lnxbenchd design

How Workbench works, how lnxbenchd stands in for a Mac, and the things that
were learned the hard way. Paths that aren't lnxbenchd's (`Bench/…`,
`BenchKit/…`, `bench-session/…`, `relay/…`) are in the upstream
[Workbench](https://github.com/mattbirchler/workbench) repo.

## Goal

Run Claude Code agents on **Linux hosts** and drive them from Workbench on
the Mac and from the iPhone app, **in addition to** remote Macs. The Mac app
stays a Mac app; the GUI isn't ported.

**Ground rule: don't change the Mac or iPhone app** (D-003). Workbench is
developed very actively; patching the app would mean syncing with upstream
all the time.

This works because the Mac adds a remote host from a pasted link
`bench://pair?host=<name>&token=<token>` (`AddMacSheet.swift`,
`PairingInfo(url:)`), connects to `wss://<host>/ws` with ordinary TLS
validation (certificate pinning is only for the home-network path), and only
judges host names ending in `.ts.net`. Any name with a valid certificate
works, and nothing checks that the other end is a Mac.

## How Workbench works (what matters here)

- **App:** SwiftUI/AppKit; terminals are libghostty.
- **BenchKit** (`BenchKit/`): the Swift package shared by the Mac and iPhone
  apps: protocol, transcript parsing, diffs, git changes, worktrees, plus
  SwiftUI views under `UI/`.
- **Agents run in real terminal tabs.** The app reads each tab's screen and
  window title and sends key presses (`Bench/Agents/AgentTerminalDriver.swift`,
  `Claude/`), plus hooks and the transcripts in `~/.claude/projects`.
  `Bench/Terminal/TerminalManager.swift` decides when to act.
- **Remote Macs** (`Bench/Remote/`): a Mac pairs with another Mac's Workbench
  and shows its projects, chats, changes and files; a remote shell tab is
  just `ssh -t <host>`.
- **The remote protocol** is the iPhone companion protocol:
  `BenchKit/Sources/BenchKit/CompanionProtocol.swift` (JSON over WebSocket).
  The Mac's server is `Bench/Companion/CompanionServer.swift` (port 48800 on
  localhost), its snapshots are built by `CompanionSnapshots.swift`. A
  `welcome` carries `protocolVersion` and a `features` list, so a server can
  say what it doesn't do. Clients don't ask for features; they look at what
  the welcome offers.
- **Reachability on the Mac:** Tailscale Serve (HTTPS on
  `<mac>.<tailnet>.ts.net`), or a TLS listener on the home network with a
  self-signed certificate, found by Bonjour and pinned by fingerprint.

## How lnxbenchd does it

**Standalone, not a patch to upstream.** SwiftPM can't depend on `BenchKit/`
(a package in a subdirectory), and its Linux fixes would be changes to
upstream code, so:
- lnxbenchd **carries its own copy** of what it needs (`Sources/BenchCore`
  from BenchKit, `Sources/BenchServer/Upstream` from the Mac app), fixed for
  Linux and kept apart from its own code, with the upstream commit and every
  change in `UPSTREAM.md`.
- `make drift` compares that copy and the protocol with an upstream checkout
  and lists what changed, so updates are deliberate and small.
- Tests use upstream's recorded fixtures and goldens, so screen reading and
  transcript parsing behave as on the Mac.

**Terminals:** tmux on its own socket (D-004). One tmux session per tab,
started by the user's login shell as an interactive one (`$SHELL -lic`),
like a terminal tab, so the user's own environment applies. The tmux server
gets its own systemd scope, so agents outlive a restart of lnxbenchd.
Upstream's hooks (`--settings`) write state files, which the sidebar is
built from. A tab ends when Claude does, except when something else killed
it (it never removed its session record, and had run for 10 s): then, as
on the Mac, Claude starts again in the same tab, resuming its conversation.

**A tab's terminal on another Mac** (D-020): `tmux capture-pane` as
plain rows and the cursor, polled four times a second per client while it
shows one, with only the rows that changed sent after the first screen.
Keys go in with `send-keys`, scrolling uses tmux's copy mode, and a
terminal nobody shows any more is taken out of it. Before a message is
typed from a chat, a Claude Code panel over the message box is closed, and
one a slash command opens is closed again and explained
(`TerminalPanels`).

**Automations** (D-019) are upstream's scheduler as an actor
(`Automations`), looking every 30 s and starting each run through the
same paths as a client's new agent or tab (`AutomationRunner`).

**Projects** are the folders in `config.toml`, which Workbench edits too:
adding (`addProject`, with a folder browser) and the project menu
(`projectMenu`: rename, icons, hidden worktrees, phone notifications,
remove) write it back and take effect at once (D-015). Worktrees made
outside Workbench are listed from `git worktree list`, as on the Mac.

**Mac-only requests** (simulators, dictation, Mac activity) are left out of
`features`, or answered with `problem`.

## Connections

The client (Mac app or phone) opens **one** WebSocket to the host,
`wss://<host>/ws`, and everything flows back over it. The host never connects
to the client. Its only other connections go **out**, to upstream's relay
`workbench-push.vercel.app` (`relay/`): `/api/push` forwards phone
notifications to Apple. lnxbenchd seals notification text with a key only the
paired phone has, so the relay sees only "Open Workbench to see what
happened"; lock screen dashboard updates can't be sealed (D-006).
`push_relay = "off"` stops all of it. Not used: the offline prompt queue
(for a Mac that sleeps) and Workbench's newer relay transport.

Each connection keeps what it was last sent. An app whose hello accepts it
gets only the projects that changed after the first whole list, and icons
as a list of hashes it asks from; nothing is sent compressed (D-021).

So a host needs no route into the client's network; a VPS works as long as
the client can reach its name.

Constraints from the stock app: pairing takes `wss://` only, so **every host
needs a name with a valid certificate** (D-005). The app's "Open Shell" runs
`ssh -t <pairing host>`, so the name should also reach the host itself over
ssh (point it at the host, not at a load balancer in front of several).

## Security

**Upstream** (`CompanionServer.swift`): the first message must be
`hello(token:device:)`. The token is 256 bits from the system CSPRNG
(`PairingInfo.makeToken`), **one shared bearer token** for every paired
device; failed hellos are throttled only on the home-network listener.

**What a token holder can do:** start agents with any prompt, approve tool
calls, change permission mode, read and save project files, add projects.
That is code execution as the host's user: **treat a token like an SSH key**.

**lnxbenchd** (all server-side; the app doesn't notice):
- A token per device (`pair --device`), stored as SHA-256 hashes, compared in
  constant time; `revoke` removes one device and drops its connections.
- Failed hellos throttled on every path: a throttled address waits before
  its refusal, but a valid token always gets in. A 15 s hello deadline.
- Scope: only configured projects; diffs only for changes in the current
  snapshot, files only from the project's list and only if they resolve
  inside it (no `..`, no symlinks out). Previews reach only ports a
  process in one of lnxbenchd's tabs is listening on (D-017). Shortcuts
  run only commands the config lists (D-018).
- Plain `ws://`, so listen only where the TLS proxy can reach it, and where
  the host has a firewall, let only the proxy reach the port.
  `trusted_proxies` decides whose `X-Forwarded-For` is believed.

## Things learned the hard way

- **Keys sent too early are lost.** A hook can report a picker before Claude
  Code has drawn it, and keys sent then vanish. lnxbenchd waits for the
  picker on screen (permissions) or repeats the move (trust prompt).
- **Claude Code asks things before any hook runs.** The trust question, and
  now and then a new one after an update. lnxbenchd knows the trust question
  by its words (upstream's driver) and reads any other `❯` picker that ends in
  "Enter to …" off the screen, so the app gets a question card either way.
  If neither matches, the tab keeps showing the `tmux attach` command.
  Notices between turns ("Autocompact now defaults to 400k tokens", in place
  of the message box) are read the same way once a turn is done.
- **Not a "headless" server.** Upstream's own Linux host (v0.20) sends the
  `headless` feature, and the apps then hide Changes, Files, branch agents
  and the inspector. lnxbenchd has all of those, so it doesn't send it and
  the apps treat it as a Mac.
- **Claude Code's wording changes.** From 2.1.341 its key hints are lowercase
  ("enter to confirm", "esc to close"), which broke every check that read
  them. Match hint text without regard to case, and keep a screen from the
  version that changed in the tests.
- **Not every picker is numbered.** Some confirmations are `❯ No / Yes`,
  starting on No, so Return answers No. Allow moves to Yes, checks the
  screen, then presses Return.
- **Some commands open panels.** `/usage`, `/status`, `/help` and others open
  a full-screen panel that waits for Esc; nothing reaches the transcript and
  the next message would go into the panel as keystrokes. lnxbenchd refuses
  those with a reason, and a tab with a panel open says so.
- **The Stop hook can beat the transcript.** Claude's final message may land
  after the hook fires, so the summary is reread for 30 s after a stop.
- **Ctrl+Return needs `extended-keys on`** in lnxbenchd's tmux server
  (send-now for queued messages).
- **Sign-in from an interactive shell.** Claude Code's credentials may be
  set up in `.bashrc`, which a non-interactive shell never reads; hence
  `$SHELL -lic`.
- **Tailscale and Docker:** with the proxy in a Docker container on a
  Tailscale subnet router, `--snat-subnet-routes` (on by default)
  masquerades forwarded tailnet traffic, so the proxy sees the Docker
  gateway as every client's address and IP allowlists fail. Turn it off
  (`--snat-subnet-routes=false`).
- **musl** lacks `posix_spawn_file_actions_addclosefrom_np`; the static
  binaries close what `/proc/self/fd` lists instead. The static SDK has no
  Swift Testing, so `lnxbenchd doctor` is the check of a release binary.

## Risks

The drivers read Claude Code's exact terminal UI, so a Claude Code release
can break them; upstream fixes its Mac copy, and lnxbenchd picks the fix up
through the drift check. A new app release may bump the protocol; on a
`protocolVersion` mismatch the client connects anyway and shows a banner,
and lnxbenchd follows.
