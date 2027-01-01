# Decisions

Open decisions are settled by the maintainer; record the answer and date here.

## D-001 Language — DECIDED 2026-11-25: Swift
Swift or Go.
- Swift: copy upstream's protocol types, transcript parsers and terminal
  drivers (`BenchKit`, `Bench/Agents`), test against upstream's fixtures, and
  track upstream with a mechanical drift check. Cost: Swift on Linux
  (toolchain, SwiftNIO), less familiar territory.
- Go: usual tooling and single static binaries, but the protocol (Swift
  `Codable` enum encoding), transcript parsing and screen drivers must be
  re-implemented and kept in step with upstream by hand.
Swift, because following upstream is the long-term cost.

## D-002 Licence and publishing — DECIDED: MIT (2026-11-25), public (2026-11-26)
MIT (`LICENSE.md`), compatible with the MIT upstream code it carries, which
keeps its own notice (`LICENSE-workbench`, since moved to `Licenses/workbench.txt`). Published as lnxbenchd (D-009).

## D-003 No changes to the Workbench apps — DECIDED 2026-11-25
Everything lives server-side so the stock Mac and iPhone apps work unchanged;
we don't maintain a fork of the app. An upstream checkout is a reference
copy only.

## D-004 Terminal backend — DECIDED 2026-11-25: tmux
tmux on its own socket (`tmux -L lnxbenchd`, configurable): one tmux session
per agent tab, the screen read with `capture-pane`, keys sent with
`send-keys`, text pasted with `paste-buffer -p`, the agent's title from
`#{pane_title}`. Sessions outlive a restart. Chosen over libghostty's
terminal core (identical screen text, but a Zig/C build on every host and no
proven headless mode). The user's default tmux server is never touched.
Watch: screen text that differs from Ghostty's and trips the drivers' screen
reading.

## D-005 TLS from a proxy in front — DECIDED 2026-11-25
The stock app only connects with `wss://` and a valid certificate (plain
`ws://` is debug builds only), and Workbench's own path, Tailscale Serve,
needs a tailnet that issues HTTPS certificates (a Headscale tailnet doesn't).
So lnxbenchd speaks plain `ws://` and each host gets a name with a real
certificate on a TLS proxy in front (Caddy, nginx, or Tailscale Serve where
it works). Terminating TLS in lnxbenchd itself is possible later.

## D-006 Lock screen dashboard defaults to counts — DECIDED 2026-11-25
Live Activity updates can't be sealed, so what the dashboard shows passes
through Workbench's relay and Apple in the clear. The default is `counts`
(project names and working / needs you / finished, no text about what
Claude is doing), adjustable to `off` or `full` with
`lnxbenchd dashboard <level>`. Notifications stay sealed regardless.

## D-007 No Codex — DECIDED 2026-11-26
lnxbenchd is Claude Code only: upstream's Codex driver and transcript reader
aren't wired up (BenchCore's copies of the Codex parsing stay, untouched,
since they come with the shared files). New tabs are always Claude.

## D-008 Code colors with tree-sitter — DECIDED 2026-11-26
lnxbenchd finds code colors as the Mac does: tree-sitter through
SwiftTreeSitter, upstream's `SyntaxColors` logic ported, with grammars at
the commits upstream's CodeEditLanguages 0.1.21 was built from. Two changes
from the Mac:
- **MIT-licensed queries only.** CodeEditLanguages has no licence, so its
  highlight queries and language table aren't copied; lnxbenchd uses each
  grammar's own queries (MIT) and its own small language table. Colors are
  the same kinds, sometimes on slightly different words.
- **17 grammars (18 languages), not 37.** All 37 are 590 MB of C, 1.7 GB of
  git history, and long compiles; the 17 (Swift, Go, go.mod, Python,
  JavaScript, TypeScript, TSX, JSON, YAML, TOML, bash, HTML, CSS, Markdown,
  SQL, Dockerfile, C, Rust) are 77 MB of C, fetched as checksummed tarballs
  (~7 MB) by `make grammars`, not kept in git. The binary grows by about
  12 MB. Svelte has no grammar on the Mac either.
More languages: add a row to `scripts/grammars.py` and `Package.swift`,
`--queries`, and a table entry.

## D-009 Renamed lnxbenchd, published apart from deployments — DECIDED 2026-11-26
The project started as `benchd` in a private repo that also held one
deployment's hosts and status. For publishing it was renamed **lnxbenchd**
and split: this repo holds only the code and generic docs, with a new
history; deployments keep their notes elsewhere. Project ids still hash the
old name (`Projects.id(for:)`), so the apps keep their places.

## D-010 A token per device — DECIDED 2026-11-25
Upstream's Mac has one shared bearer token for every paired device, and
revoking means unpairing everyone. lnxbenchd gives each device its own token
(`pair --device`), keeps only SHA-256 hashes (mode 600), compares in constant
time, and `revoke` drops one device's connections within seconds. Failed
hellos are throttled on every path, but a valid token always gets in (a
throttled address only waits longer for its refusal), so a paired device is
never locked out by someone else's guessing. The app notices none of this:
it sends whatever token its link carried.

## D-011 Notifications sealed only — DECIDED 2026-11-25
Phone notifications go through Workbench's relay, which holds the iPhone
app's push key. lnxbenchd sends them **only sealed**: the key (HKDF of the
device's token and the host, as upstream's `NotificationSeal.key`) is
derived at pairing and kept with the device, since only token hashes are
stored. The relay and Apple see "Open Workbench to see what happened", and
the phone opens the seal. A device without a seal key gets no
notifications rather than clear ones. `push_relay = "off"` sends nothing.

## D-012 Not offered: the relay transport and the offline queue — DECIDED 2026-11-26
Workbench 0.10.2 added a relay transport (`relay`) for reaching a Mac with no
direct path, and has an offline prompt queue for a Mac that sleeps. A Linux
server has a name of its own (D-005) and doesn't sleep, so lnxbenchd offers
neither; clients connect directly as before.

## D-013 Terminal-only commands are refused — DECIDED 2026-11-26
Claude Code commands that open a full-screen panel (`/usage`, `/status`,
`/help`, argless `/model` and `/effort`, `/theme`, `/login`, and the like,
from upstream's `ChatCommand` and `SlashCommand.builtIn` lists) would take
the next message as keystrokes, and a remote session has no terminal view in
the app. lnxbenchd refuses them with a reason, and a tab with a panel open
says so instead of taking messages. Other commands run, and they and their
output go to clients as cards (`keepsCommands`).

## D-014 Phone notifications on for every project by default — DECIDED 2026-11-27
The Mac's project menu has "Send Notifications to iPhone" per project, off
by default there, since you're usually at that Mac. A Linux host is where
you're not, and lnxbenchd sent notifications for every project before the
menu existed, so lnxbenchd turns them **on** by default; the menu turns a
project off (kept in `project-settings.json` in the state folder). A
worktree follows its project.

## D-015 The Mac's project menu — DECIDED 2026-11-27
lnxbenchd offers `projectMenu` when it knows its config file, as it does
`addProject`, so the Mac's right-click menu on a host's projects works:
- **Rename** and **Use Folder Name** write the project's `name` in
  `config.toml`.
- **Remove from Workbench** takes the project out of `config.toml` and closes
  its tabs and its worktrees' tabs, as the Mac's confirmation says; the
  folders stay.
- **Icons:** the Mac's rules (`.bench/icon.*`, then an Xcode app icon, then
  a web logo), sent as 128-pixel PNGs (ImageMagick shrinks them; without
  it, a small PNG goes as it is). **Choose Icon…** writes `.bench/icon.<ext>`
  in the project, **Reset Icon** moves it to the freedesktop trash (as the
  Mac uses its Trash), and **Ask an Agent to Set Icon** is a tab with
  upstream's prompt; icons are looked for again every 10 s.
- **Worktrees made outside Workbench** (in a terminal, or by Claude Code)
  show under their project, as on the Mac; **Remove from Sidebar** hides one
  and closes its tabs, **Show Hidden Worktrees** brings them back. Only
  worktrees lnxbenchd made can be discarded.
- **Send Notifications to iPhone:** per project (D-014).
- **Claude Account** isn't shown: lnxbenchd uses the one account its user
  is signed in with.

## D-016 Questions before Claude Code starts, and trusting project folders — DECIDED 2026-11-27
Claude Code asks some things in its terminal before any hook runs, most
often whether to trust a new folder. Upstream's driver reads the trust
question; lnxbenchd also reads any other picker shown then (cursor `❯`,
"Enter to …" at the bottom), so the app gets a question card instead of
only a pointer to the terminal. If a tab still can't be read, its message
keeps the `tmux attach` command for as long as the tab is there.

`trust_project_folders` (off by default) answers the trust question with
yes for you, and only when it names the folder the tab was started in. It
answers on screen as you would, rather than writing Claude Code's own
`~/.claude.json`, which Claude Code rewrites while it runs. It's for hosts
where every configured project is your own code: a trusted folder's
settings and hooks can run commands. Without it, the card asks.

## D-017 The sidebar's sections, the day, artifacts, dev servers and previews — DECIDED 2026-12-15
lnxbenchd offers `placement`, `artifacts`, `day` and `previews`, as the Mac does:
- **Placement:** pinned, Active, Recent and Inactive follow upstream's
  `AppStore.section(of:)` with its standard times (Active for 6 hours after
  use, Inactive after a day). Use is a tab started or resumed from a client,
  or a transcript Claude Code wrote there (so terminal work counts). Kept in
  `project-settings.json`. Unlike the Mac, **Move to Inactive doesn't close
  the project's tabs**: on a host nobody looks at, an agent shouldn't end
  because of where its project sits in a sidebar.
- **Day:** upstream's day reader and wait log, over every project and
  worktree lnxbenchd lists. Agents' worktrees that are gone aren't listed
  (the Mac keeps closed ones). Today's cost line comes from the Usage
  page's ledger (D-018).
- **Artifacts:** upstream's reader of Claude's published pages, from the
  project's transcripts.
- **Dev servers and previews:** ports listening under a tab are found in
  `/proc` (by `BENCH_TAB_ID`, which tabs start with, or else the pane's
  process tree) and listed under the project. **Every paired device may
  open previews** of them, tunnelled over its connection to `localhost`;
  only ports found under a tab are connected, nothing else on the host. A
  paired device can already run commands as the host's user, so this
  doesn't widen what a token allows.

## D-018 Shortcuts, side questions, send tasks and the Usage page — DECIDED 2026-12-15
lnxbenchd offers `shortcuts`, `sideQuestions`, `sendTasks` and `usage`:
- **Shortcuts** are `[[shortcut]]` blocks in `config.toml` (name, command,
  optional symbol, project, required file, reuse), since the Mac keeps its
  own in its settings, plus the Mac's dev server button (`dev_button`, on by
  default: `npm run dev` and the like where package.json has a dev script).
  A client can only run commands the config lists. Each runs in its own
  tmux session (`shell-<id>`) on lnxbenchd's socket, in the project's
  folder through the login shell; stopping one ends that session. Their
  ports count as the project's dev servers, so previews reach them.
- **Side questions** (`/btw`) run upstream's one-off `claude -p` on a
  forked, unsaved copy of the tab's conversation, with hooks off; a tool
  call kills the run before it happens. **They use the plan**, mostly from
  the prompt cache. Not counted in the Usage ledger.
- **Send tasks** asks Haiku once (upstream's one-shot `claude -p`, no tools,
  no settings, no session saved) to split a message into tasks for the
  configured projects, then starts an agent on its own branch for each
  task kept. **The split uses the plan.** Linear tickets aren't picked up.
- **Usage page:** upstream's ledger of every transcript in Claude's folder,
  priced at API rates, its daily totals saved in the state directory, read
  again at most every 10 minutes while a client shows it. How Claude Code
  is billed (plan or API key) isn't said.

## D-019 Automations — DECIDED 2026-12-23
lnxbenchd offers `automations`, as the Mac does: prompts sent to a new
Claude agent on a schedule, made, edited, paused, run and removed from the
Mac's Automations page or the iPhone app. The rules are upstream's
`Automations`, unchanged:
- A run is an agent on a new branch and worktree, or a new tab in the
  project's own folder, on the model and effort the automation names (none:
  Claude's own). The prompt carries upstream's note that nobody may be
  watching.
- The scheduler looks every 30 s. A time missed while lnxbenchd was stopped
  runs once when it's back, unless that's more than 6 hours late or the
  automation skips missed times. A scheduled run is skipped while its last
  is still going, or while the plan's 5-hour or weekly use is past the
  automation's limit (80% unless set). Three failures to start in a row
  pause it; each failure is a phone notification (the "messages" kind).
- A run that finished with nothing changed and no commits of its own is
  removed (worktree and branch) when the next one starts.
- Times are the host's clock and time zone.
- **Runs use the plan, unattended**, and unlike a Mac a host doesn't sleep,
  so every scheduled time comes. Only Claude runs here (D-007): an
  automation naming another agent fails with a reason.
- There's no command-line equivalent of the Mac's `bench schedule` yet.

Kept in `automations.json` in the state directory, with the last 300 runs.

## D-020 The terminal on another Mac, command output, and push tokens — DECIDED 2026-12-30
From Workbench 0.21, asked for by the maintainer:
- **`terminal`:** a Mac can show a tab's terminal and type into it (Mac
  only; the iPhone doesn't ask). The screen is `tmux capture-pane` as plain
  rows with the cursor, four times a second while a Mac shows it and not at
  all otherwise. Typing, pasting, keys and scrolling (tmux's copy mode) come
  through only for a terminal that client is showing; the Mac's own
  shortcuts aren't passed on. Once nobody shows it, a terminal scrolled back
  goes back to its latest output, since Claude's message box is read off
  the screen. This is what makes Claude's sign-in, its panels and pickers
  lnxbenchd can't read usable from the Mac.
- **`commands`:** what slash commands print was already in transcripts.
  Offering it lets the apps send them. A panel Claude Code has open over its
  message box is closed before a message is typed, and one a command opens
  is closed again and explained (upstream's `TerminalPanels`). The built-in
  commands lnxbenchd already refused with a reason (`/login`, `/resume`,
  pickers) still are.
- **`pushUnregister`:** a phone that turns notifications off or unpairs
  stops getting them. Only its own token: one paired device can't turn off
  another's.
- **Not offered: `fcmPush`** (notifications for Android phones through
  Firebase). Its app isn't out yet, and nobody here uses one. A
  `registerPush` naming another service than Apple's is ignored.

## D-021 Sending the apps less — DECIDED 2026-12-31
From Workbench 0.22, asked for by the maintainer. An app says in its hello
(`accepts`) which newer ways of sending it reads:
- **`projectChanges`:** after the first whole project list on a
  connection, only the projects that changed (upstream's `ProjectsUpdate`).
  With agents working the list changes about once a second, nearly always
  in one project, so this is most of what a phone was sent.
- **`iconList`:** icons as a list of hashes; the app keeps them and asks
  (`wantIcons`) only for ones it doesn't have.
- **Not sent: `deflate`** (compressed messages). It needs zlib built into
  the static binaries, and upstream's own Linux host doesn't compress
  either. Apps tell packed messages from plain ones, so sending plain ones
  is always fine.

Older apps, without `accepts`, get everything whole as before.
