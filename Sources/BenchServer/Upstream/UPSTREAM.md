# Copied from the Workbench Mac app

These files come from upstream Workbench's Mac app (`Bench/`), not from
BenchKit, at the same commit as `Sources/BenchCore`
(19b63f840c641d0a846d2f5cde34b07f51a763a6, 2026-12-31). Since v0.20 upstream keeps some of them in
BenchKit, shared with its own Linux host: `AgentTerminalDriver`,
`ClaudeTerminalDriver` and `TranscriptStreamer` are now
`BenchKit/Sources/BenchKit/<same name>.swift`, and the hooks and state
reading are `BenchKit/Sources/BenchKit/AgentHooks.swift` and
`AgentState.swift`. The From column gives where each was first copied from. MIT, © 2026 Matt Birchler; see
`Licenses/workbench.txt`. They live in BenchServer, not BenchCore, so the copies
keep upstream's internal access.

| File | From | Changes |
|------|------|---------|
| `AgentTerminalDriver.swift` | `Bench/Agents/AgentTerminalDriver.swift` | `import BenchCore`; `TerminalSurfaceView.SpecialKey` → `AgentKey` (upstream's, in BenchCore since v0.20; tmux's names for it in `Tmux.swift`) |
| `AgentReader.swift` | `Bench/Terminal/AgentReader.swift` | `update(transcript:since:completion:)` is `read(transcript:since:)`, returning the agents; a lock in place of the dispatch queue; no `SubagentReading` |
| `ClaudeTerminalDriver.swift` | `Bench/Agents/Claude/ClaudeTerminalDriver.swift` | as above; `abbreviatingWithTildeInPath` → `Paths.abbreviatingHome` (not on Linux); `openPanel(in:)` from v0.21 |
| `AgentHooks.swift` | `AgentHookCommands` and `shellQuote` from `Bench/Agents/AgentProvider.swift`; `hooks` and `ignoringSubagentsDuringPicker` from `Bench/Agents/Claude/ClaudeProvider.swift` | excerpts; left out: the `commandsChanged` hook (about the `bench` command), the PreModelSwitch hook, `diskAccessHint` (macOS's Full Disk Access) and v0.22's `simulatorTurn` (simulators, on the Mac) and the rest of `AgentProvider` (other agents' setup), `tomlQuote`; the status line step, `settings` and `userStatusLine` (one Claude folder, passed in) from `ClaudeProvider.swift`, and `statusLimits` from `Bench/Agents/Claude/ClaudePlanLimits.swift`, are in; the StopFailure hook (a turn that ends on an API error, as upstream's efb7b12) is in; `nonisolated(unsafe)` on the constant dictionaries (upstream's app target is main-actor by default) |
| `AgentDetails.swift` | `AgentState`, `AgentDetails` and `read()` from `Bench/Terminal/AgentStateWatcher.swift`; `lastMessage(in:)` from `Bench/Agents/Claude/ClaudeTranscripts.swift` | the reading is `StateReader.read(folder:)`, called on lnxbenchd's tick instead of from a folder watch; the final message is the stop's own `last_assistant_message` (upstream's e79eb52), or else read from the transcript, and then not cached for the first 30 s after a stop but read again each time (the Stop hook can run before the message is written, when the last one is the previous turn's); no recaps (the summary is how the final message starts); notifications left out; upstream's per-file cache left out (lnxbenchd reads on its tick), as are `switchedEffort` and `switchedAt`, and the second read 1.5 s after a compaction (lnxbenchd reads transcripts on its tick anyway); v0.22's `compactTrigger` and `onlyCompacted` left out: they keep the Mac's tab from looking busy while Claude compacts by itself, and lnxbenchd goes by the hooks, where compacting never counts as work |
| `SessionHistory.swift` | `Bench/Terminal/SessionHistory.swift`; `folder(forProject:)` from `Bench/Agents/Claude/ClaudeTranscripts.swift` | excerpt: Claude only, one Claude folder (no accounts, no Codex), so `load` lists one folder; `file(ofSession:)` takes only file-name characters; `readClaude`, `textInCutOffLine` and `prompt` unchanged |
| `SlashCommandLibrary.swift` | `Bench/Model/SlashCommandLibrary.swift` | an enum with `find(projectPath:home:)` and what it uses, unchanged; the observable cache and `find(projectPath:)` left out |
| `ClaudeSessionStats.swift` | `Bench/Agents/Claude/ClaudeSessionStats.swift` | unchanged |
| `TranscriptUsage.swift` | `Bench/Terminal/TranscriptUsage.swift` | the reader's `update(path:completion:)` is `read(path:)`, returning the info; a lock in place of the dispatch queue; Claude's lines only |
| `Git.swift` | `Bench/Git/Git.swift` | `run` on `Subprocess` (posix_spawn) in place of Process and `Tools.git`, with its input and timeout passed on (`Subprocess` kills with SIGKILL); the ProfrawLitter sweep left out |
| `FileLister.swift` | `FileLister` and `FileReader` from `Bench/Git/FileListMonitor.swift` | each path copied out of its `Data` slice before decoding (a slice can trap `String(decoding:)` on Linux); the FSEvents monitor left out (`Repos` reads on lnxbenchd's tick) |
| `ArtifactLibrary.swift` | `Bench/Model/ArtifactLibrary.swift` | an enum with `load(path:claudeHome:includingLocal:)` and its scanner, read synchronously; one Claude folder, Claude's transcripts only; the observable cache left out; the pages in `.bench/artifacts` only for clients with the artifactPages feature (older ones can't open them), with Claude the only agent name |
| `DayActivity.swift` | `DayReader` and `WaitLog` from `Bench/Model/DayActivity.swift` | the reader takes `claudeHome` and reads Claude's transcripts only; the wait log is one per server, in the state directory, behind a lock; `DayActivity` itself is `Sources/BenchServer/Day.swift`, lnxbenchd's own |
| `UsageLedger.swift` | `ModelPrice`, `UsageTally`, `UsageBucket` and `UsageLedger` from `Bench/Model/UsageLedger.swift`; `companionUsage` from `Bench/Companion/CompanionExtras+Mac.swift`; `ModelFamily` (its name) from `Bench/Views/UsageView.swift` | an actor over one Claude folder, saved in the state directory; `refresh(ifOlderThan:)` for the Mac's pacing; background calls and the DEBUG report left out; `paysPerToken` and `provider` not said; `memmem`'s needle unwrapped for Linux |
| `TerminalPanels.swift` | `BenchKit/Sources/BenchKit/TerminalPanels.swift` (v0.21) | not on the main actor: the screen, whether Claude is asking and the key press are async closures (tmux, from the `Sessions` actor), so `open` is an async function; internal access |
| `TranscriptStreamer.swift` | `Bench/Companion/TranscriptStreamer.swift` | an actor whose methods return what upstream passed to main-thread completions; Claude's format only; pictures not shrunk (`ImagePreviews` not copied) |
| `MarkdownImages.swift` | `Bench/Companion/MarkdownImages.swift` | no ImageIO or UTType: a file is a picture by its first bytes (`mediaType(of:)`, the kinds ImageIO draws), and its size is measured by `ImagePreviews` (ImageMagick); `~` expanded by hand; the regex without `nonisolated(unsafe)` (Sendable on Linux). Attached where upstream does: the streamer's reads and `ImagePreviews.find` |

`Sources/BenchServer/Shortcuts.swift`, `SideQuestions.swift` and `Tasks.swift`
(lnxbenchd's, not in this folder) follow upstream's `TabShortcuts`,
`PackageManager.devCommand` and `CompanionSnapshots.companionShortcuts`;
`Bench/Terminal/SideQuestions.swift` and `ClaudeBackground.sideQuestion`
(its `LineBuffer` unchanged); and `Bench/Git/TaskSplitter.swift`,
`ClaudeBackground.oneShot`, `AgentRunner.run` and `AgentLauncher.startAll`.
Shortcuts come from `config.toml` rather than the Mac's settings, and run
in tmux; Linear tickets and the usage ledger's background calls are left
out (D-018).

`Sources/BenchServer/DevServers.swift` and `PreviewTunnels.swift`
(lnxbenchd's, not in this folder) follow upstream's `Bench/Terminal/PortScanner.swift`
and `Bench/Companion/PreviewTunnels.swift`: the same rules (a tab's ports
by `BENCH_TAB_ID`, Claude Code's own left out; only those ports
connected; reads paused at a window's worth), on `/proc` in place of lsof
and SwiftNIO sockets in place of Network's. `Projects.ordered` and the
placement in `ProjectSettings.swift` follow upstream's `AppStore`
sections.

`Sources/BenchServer/ImagePreviews.swift` (lnxbenchd's, not in this folder)
follows upstream's `Bench/Companion/ImagePreviews.swift`: the same sizes
and rules on ImageMagick, WebP for HEIC, and its `find` unchanged but for
the transcript format.

`Sources/BenchSyntax/SyntaxColors.swift` (another target, since it needs
the tree-sitter grammars) ports upstream's `Bench/Views/SyntaxColors.swift`
at `a8a4038`: `kind(for:)`, the diff's old/new split (`parseDiff`), the
1,000,000-unit limit and how queries combine (the language's own, then the
one it builds on) unchanged; an actor in place of the serial queue;
`runs(in:path:)` and `colored(_:path:)` as upstream's, without AppKit
drawing. Not from upstream: the language table (`Languages.swift`, lnxbenchd's
own, since CodeEditLanguages has no licence) and the highlight queries
(each grammar's own, `Queries.swift`). The grammars are the commits
upstream's CodeEditLanguages 0.1.21 was built from; lnxbenchd builds 17 of
them (D-008).

`Sources/BenchServer/ProjectIcons.swift` (lnxbenchd's, not in this folder)
ports upstream's `Bench/Model/ProjectIcons.swift` at `a8a4038`: `.bench/icon.*`
first, then the largest image in an Xcode AppIcon set a few folders deep,
then the common web logo spots (`findIcon`, `appIcon`, `webIcon`, the
folders skipped and the order unchanged), and setting or resetting an icon
from another Mac. Changes: an actor, no AppKit (widths from PNG and JPEG
headers, `ImageSize`; the 128-pixel PNG of `CompanionSnapshots.png` made
with ImageMagick, or a small PNG sent as it is without it), replaced icons
go to the freedesktop trash, and icons are looked for again every 10 s
rather than when the app comes to the front. Hidden and outside-made
worktrees (`Projects.externalWorktrees`, `ProjectSettings`) follow
`AppStore.syncWorktrees`, `hideExternalWorktree` and `showHiddenWorktrees`,
and renaming and removing follow `AppStore.renameProject` and
`removeProject`, on lnxbenchd's own config and state.

Not taken from the 2026-12-15 update: `Git.swift`'s guard against NSTask's
4,096-argument limit and its new `ignoredFolders`/`changedPaths` (for Mac
features lnxbenchd doesn't have; `Subprocess` uses posix_spawn);
`TranscriptUsage.swift`'s switch to `shortTokens` (in `UI/`; same output);
`ClaudePlanLimits.swift`'s Keychain lookup (macOS); the
`AgentTerminalDriver` requirements for screen-watched agents (Codex,
Antigravity).

`Sources/BenchServer/Automations.swift` (lnxbenchd's, not in this folder)
is upstream's `Bench/Model/Automations.swift` as an actor: the same rules
and wording, with what it needs (start, look, percentUsed, tidy, announce)
handed in as `Hooks` instead of closures set by the app, and a loop in
place of the Timer and wake notification. `AutomationRunner.swift` follows
upstream's `AutomationRunner` (`start`, `tidy`, `sight`) and BenchApp's
`percentUsed` and `announce` on lnxbenchd's projects, tabs and
notifications (D-019). `Tests/BenchServerTests/Upstream/AutomationsTests.swift`
is upstream's `AutomationsTests`, awaiting the actor and with its hooks in a
`Harness`; the sheet's `AutomationDraftTests` aren't copied.

`Sources/BenchServer/LocalPages.swift` (lnxbenchd's) follows upstream's
`Bench/Companion/ArtifactTabs.swift` `read`: the same limit, revision and
scoping (`LocalArtifacts.page`). No project lists pages as open in tabs
(`artifactTabs`): lnxbenchd has no browser tabs.

Not taken from the 2026-12-23 update: `bench artifact` itself (lnxbenchd
has no `bench` command, and upstream doesn't tell Claude about it),
`SessionHistory.transcript(ofSession:)` and `AgentTerminalDriver`'s
`finishedUpdate` and `StartupPrompt.updates` (Codex's self-update). Taken
by hand into lnxbenchd's own files: the Claude tab's `Interrupt` hook and
the per-session status line files (`AgentHooks.swift`, with
`PlanUsageMonitor`'s reading of them in `Sessions.planUsage`), `closing`
(`AgentStateWatcher`, with `MarkdownPlain` for `summary`), Claude's title
without its mark (`CompanionSnapshots`, through `AgentTitle`), a killed
Claude starting again in its tab (`TerminalSession.terminalChildExited`,
in `Sessions.refresh`: Claude's session record still there and at least
10 s since it started), the Changes refresh fetching first
(`CompanionSnapshots.refreshNow`) and `readFilePart` (`CompanionServer`).

Tests copied the same way are in `Tests/BenchServerTests/Upstream/`:
`ClaudeTerminalDriverTests.swift` and `ClaudeHooksTests.swift` (imports;
`ClaudeProvider.hooks` → `ClaudeHooks.hooks`; shells filtered to those
installed; the hook's input written with `try? write(contentsOf:)`, since a hook that doesn't read it may exit first and the broken pipe trapped), and `ClaudeHookReplayGoldenTests.swift` (from `HookReplay.swift`,
`ClaudeSessionGoldenTests.swift` and `Golden.swift`, reading state with
`StateReader`; the same `try? write(contentsOf:)`), and
`ClaudePastSessionGoldenTests.swift` (`thePastSessionsRow` from
`ClaudeReadersGoldenTests.swift`, calling `SessionHistory.readClaude`), and
`ClaudeSubagentsGoldenTests.swift` (`theSubagentsOfASession`, the same file,
with `read(transcript:since:)`), `ClaudeUsageGoldenTests.swift`
(`whatTheMetersAndChecklistRead`, with `read(path:)`) and
`SlashCommandLibraryTests.swift` (unchanged but for the import), and
`QuestionAnswerTests.swift` (imports; the keys that answer Claude's
question picker). The hooks test's parallel-question case runs in `/bin/sh`, not zsh. Its goldens in `Tests/BenchServerTests/Goldens/claude/` are
upstream's `BenchTests/Goldens/claude/*.hooks.txt`, `*.past-session.txt`, `*.usage.txt` and `tools.agents.txt`, unchanged.
