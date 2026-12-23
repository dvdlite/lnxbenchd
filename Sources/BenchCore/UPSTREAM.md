# BenchCore: provenance

BenchCore is a copy of the platform-independent core of upstream Workbench's
`BenchKit` package, built for Linux. Upstream is MIT-licensed, © 2026 Matt
Birchler; the licence is in `Licenses/workbench.txt`. Upstream's
files carry no per-file headers.

- Upstream: https://github.com/mattbirchler/workbench
- Upstream commit: c34f0ac714aba3c37c8f1acba98cb078d722bd02 (2026-12-23, v0.19-88, iPhone 1.4.2-105)
- Copied on: 2026-11-25; updated 2026-11-26, 2026-12-15 and 2026-12-23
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

Changed (every change is a Linux build fix; behaviour is unchanged):

| File | Change |
|------|--------|
| `ChatTiming.swift`, `Perf.swift` | `import OSLog` → `#if canImport(OSLog)`; on Linux `LinuxShims.swift` provides no-op `Logger`/`OSSignposter` |
| `NotificationSeal.swift`, `OfflineQueue.swift`, `SelfSignedCertificate.swift`, `RelayChannel.swift`, `RelayRoom.swift` | `import CryptoKit` → `#if canImport(CryptoKit) … #else import Crypto` (swift-crypto, same API) |
| `QueueRelay.swift`, `CompanionSocket.swift`, `RelayConnection.swift`, `RelayRoom.swift` | `import FoundationNetworking` when available (`URLRequest`, `URLSession`) |
| `RelayChannel.swift`, `RelayRoom.swift` | `SecRandomCopyBytes` → `SystemRandomNumberGenerator` when `Security` isn't there (both are CSPRNGs) |
| `SecureConnection.swift` | `codes.contains(URLError.Code(rawValue:))` → `codes.contains { $0.rawValue == error.code }`, because that initialiser is failable on Linux |
| `CrossProjectEdits.swift` | `memcmp(a.baseAddress, b.baseAddress, n) == 0` → `bytes.prefix(n).elementsEqual(…)`, because Linux's `memcmp` takes non-optional pointers |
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
`StartingLoopTests`, `SweepShapeTests`.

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
