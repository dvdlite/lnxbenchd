# BenchCore: provenance

BenchCore is a copy of the platform-independent core of upstream Workbench's
`BenchKit` package, built for Linux. Upstream is MIT-licensed, © 2026 Matt
Birchler; the licence is in `Licenses/workbench.txt`. Upstream's
files carry no per-file headers.

- Upstream: https://github.com/mattbirchler/workbench
- Upstream commit: 2c2c85f37c26dddd5f11d371dbafd602c86e0858 (2026-12-29, v0.21-90, iPhone 1.4.2-108)
- Copied on: 2026-11-25; updated 2026-11-26, 2026-12-15, 2026-12-23, 2026-12-28 and 2026-12-30
  (upstream changes merged three ways into the copies, new files copied)

`make drift` lists what upstream changed in these files since that commit.
When you take an update, change the commit above and keep the lists below
true.

## Sources (`BenchKit/Sources/BenchKit/*.swift` → `Sources/BenchCore/`)

Copied: every top-level file except those listed under "Not copied".
`UI/` (the SwiftUI client) is not copied.

Not copied:

| File | Why |
|------|-----|
| `AppIconChoice.swift` | App icon picker; uses bundled PNGs (`Bundle.module`) |
| `ChatComposerLayout.swift` | The message box's layout; for the apps' views only |
| `CertificatePin.swift` | Client-side pinning; uses `Security` (`SecTrust`) |
| `FeedbackScreenshot.swift` | CoreGraphics/ImageIO; app feedback only |
| `NotificationKeys.swift` | Phone keychain; uses `Security` |
| `SessionTabs.swift` | The phone's list of a project's tabs; needs `actionText` from `UI/` |
| `TurnChanges.swift` | Needs `TranscriptTurn` from `UI/`; used by the Mac's views only |
| `WidgetSnapshot.swift` | The phone's widgets; keeps its picture in the keychain (`Security`) |
| `AgentHooks.swift`, `AgentState.swift`, `AgentTerminalDriver.swift`, `ClaudeTerminalDriver.swift`, `ClaudeSessionFiles.swift`, `TranscriptStreamer.swift` | Moved here from the Mac app in v0.20, for upstream's Linux host. lnxbenchd's copies came from the Mac app before that and are adapted (`Sources/BenchServer/Upstream`, see its `UPSTREAM.md`); upstream's changes are merged into those |
| `TerminalPanels.swift` | Copied to `Sources/BenchServer/Upstream`, as it uses the driver protocol, which lives there |
| `MarkdownOffScreen.swift` | Upstream's `MarkdownPlain` and `MarkdownLead` for builds without SwiftUI; BenchCore has its own (`MarkdownText.swift`, `plainWords`) |
| `ChangesRecap.swift`, `CommitMark.swift`, `WorktreeMoves.swift` | For the apps' views: the Changes summary, the commit animation, worktree agents coming and going |
| `FirebaseMessage.swift` | Notifications for Android phones through Firebase, not offered (D-020) |

Changed (every change is a Linux build fix; behaviour is unchanged):

Upstream builds BenchKit on Linux itself since v0.20 (for its own Linux
host), so the Crypto and FoundationNetworking imports, the random bytes
and `CrossProjectEdits`' `memcmp` are its own now, and those copies match
upstream exactly.

| File | Change |
|------|--------|
| `ChatTiming.swift`, `Perf.swift` | `import OSLog` → `#if canImport(OSLog)`; on Linux `LinuxShims.swift` provides no-op `Logger`/`OSSignposter` |
| `SecureConnection.swift` | `codes.contains(URLError.Code(rawValue:))` → `codes.contains { $0.rawValue == error.code }`, because that initialiser is failable on Linux |
| `DashboardActivity.swift` | `DashboardIcons.folder` is nil on Linux: `containerURL(forSecurityApplicationGroupIdentifier:)` (app groups) doesn't exist there |

Ours, not upstream: `LinuxShims.swift`.

Extracted: `MarkdownText.swift` is the Markdown parser out of upstream's
`UI/MarkdownText.swift` (a SwiftUI view), which `MarkdownPlain` and
`MarkdownLead` read Markdown with: `Block`, `blocks(in:)`, `images(onLine:)`,
the table helpers and `escapingLoneTildes`, unchanged. `parseInline` is
lnxbenchd's own: Foundation on Linux has no `AttributedString(markdown:)`,
so it keeps a line's plain words (`plainWords`: links' text, code without
backticks, emphasis and escapes gone), which is all `MarkdownPlain` reads.

## Tests (`BenchKit/Tests/BenchKitTests/` → `Tests/BenchCoreTests/`)

`Fixtures/` and `Goldens/` are copied unchanged. Every test file has
`import BenchKit` → `import BenchCore`.

Not copied: they test `UI/` code or files that weren't copied.
`AppIconChoiceTests`, `ChatTailTests`, `ChatTurnStyleTests`,
`ComposerHistoryTests`, `DeadlineTests`, `FeedbackScreenshotTests`,
`InlineCodeTests`, `ListShorthandTests`, `LocalFilePathTests`,
`LocalResolverTests`, `MarkdownCopyTests`, `MarkdownLinkTests`,
`MarkdownQuoteTests`, `MarkdownTildeTests`, `MotionLevelTests`,
`QueueStoreTests`, `RaceOutboxTests`, `SnapshotCacheTests`,
`StatusColorTests`, `StepRunLayoutTests`, `TableCopyTests`,
`TurnChangesTests`, `BenchSymbolTests`, `FoldTests`, `MarkdownCodeLanguageTests`,
`MarkdownFindTests`, `QueuedPasteTests`, `SessionTabsTests`, `ShortTokensTests`,
`UsagePaceTests`, `ChatComposerLayoutTests`, `ChatMotionTests`,
`IconMotionTests`, `LinkSiteTests`, `RemoteFileLoaderTests`,
`StartingLoopTests`, `SweepShapeTests`, `FirebaseMessageTests`, `ProseClickTests`,
`WorktreeMovesTests`. `TerminalPanelsTests` neither: `TerminalPanels` is in
BenchServer, and lnxbenchd's tests drive it against a real tmux tab
(`SessionTests`), with its screens in `ClaudeTerminalDriver`'s own.

Changed. Each change is marked in the file with a `// lnxbenchd:` comment:

| File | Change |
|------|--------|
| `NotificationSealTests`, `QueueSealTests`, `RelayChannelTests` | CryptoKit → Crypto import, as above |
| `QueueRelayClientTests` | `import FoundationNetworking` when available |
| `SelfSignedCertificateTests` | Crypto import; the three tests that need `Security`/`CertificatePin` sit in `#if canImport(Security)` |
| `ClaudeTranscriptGoldenTests`, `CodexTranscriptGoldenTests` | The turn-grouping golden (`TranscriptTurn`, in `UI/`) sits in `#if canImport(SwiftUI)`; the message-parsing goldens all run |
| `AntigravityTranscriptGoldenTests` | The same, and the two checks on `TurnChanges` (in `UI/`) |
| `CodexLimitTests` | `warningsShowOncePerPoint` (`TranscriptTurn`) and `linksInTheMessageAreLinks` (`AlertRow`), both in `UI/`, sit in `#if canImport(SwiftUI)` |
| `CommandRunTests`, `ShellRunTests` | Tests using `TranscriptTurn` or `Outbox` (in `UI/`) sit in `#if canImport(SwiftUI)` |
| `CodeColorsTests` | `codeTextKeepsTheWholeText` (`codeText`, in `UI/`) sits in `#if canImport(SwiftUI)` |
| `ModelPickerTests` | Three asserts on `usesLimitsFaster(model:switching:)` (in `UI/`) sit in `#if canImport(SwiftUI)` |
| `SecureConnectionTests` | The `CompanionClient` suites sit in `#if false` until `CompanionClient` is copied for protocol round-trip tests |
| `DashboardActivityTests` | `widgetSnapshotKnowsWhenItLooksTheSameAndWhenItIsOld` sits in `#if canImport(Security)` (WidgetSnapshot isn't copied) |
| `BenchCommandTests` | `readmeMentionsEveryCommand` sits in `#if false`, because it reads upstream's own README |
| `MarkdownPlainTests` | A suite of lnxbenchd's own at the end, for `MarkdownText.plainWords` |

Result on Linux (Swift 6.4.3, x86_64): 575 tests in 62 suites pass.
