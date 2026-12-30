# lnxbenchd

A headless Linux server for [Workbench](https://github.com/mattbirchler/workbench),
Matt Birchler's Mac app for running Claude Code and Codex agents.

Workbench can already show the agents running on another Mac: one Mac (or
the iPhone companion app) pairs with another and drives its sessions over a
WebSocket. lnxbenchd speaks that same protocol from a Linux machine, so the
**stock** Workbench apps list a Linux host next to your Macs. You can start
agents there, follow their transcripts, answer their questions and approve
tool calls, and look at their changes and files.

![The stock Workbench Mac app on a Linux host's tab, with a Claude Code session running there](docs/screenshot.png)

*The stock Workbench Mac app, driving Claude Code on a Linux host.*

> **Status: early, but in daily use.** lnxbenchd pairs with the Mac and
> iPhone apps and runs Claude Code tabs: start one (also on its own branch),
> follow its conversation, reply with words and pictures, allow or deny,
> answer its questions, stop it, and pick up a past conversation. The Changes
> panel, diffs, code review with code colors, the file browser and file
> editing work, and so do phone notifications. Projects are added, renamed,
> given icons, pinned, moved between Active and Inactive and removed from the
> Mac's sidebar. The day's timeline, the Usage page, the pages Claude
> published or made as pages, tab shortcuts, `/btw` side questions, sending
> tasks to several projects, automations (prompts sent to a new agent on a
> schedule), the dev servers running in tabs, with previews of them in
> the app, and a tab's terminal shown and typed into from the Mac, work too.
> Claude Code only: no Codex (D-007). See [Roadmap](#roadmap).

> lnxbenchd is an independent project. It isn't made, endorsed or supported
> by Workbench or its author; please don't report lnxbenchd problems to
> Workbench.

## lnxbenchd or workbench-host?

Since version 0.20, Workbench has its own Linux server,
[`workbench-host`](https://github.com/mattbirchler/workbench/blob/main/docs/linux-host.md),
made by Workbench's author. If it does what you need, start there: it's
the official one, it installs with one command, it sets up Tailscale Serve
for you, and it can connect through Workbench's relay with no open port.

The two grew separately, from the same Workbench code. As of Workbench
0.21, lnxbenchd also has:

- the Changes panel, diffs and code review, and browsing and editing files
- agents on their own branches (worktrees)
- tab shortcuts, `/btw` side questions, the Usage page and the day's timeline
- automations, and the dev servers running in tabs, with previews
- tabs that keep running when the server restarts (they live in tmux, and
  you can attach to one yourself, or show its terminal on the Mac)

`workbench-host` keeps each session inside its own process, so a restart
ends running turns and resumes them. lnxbenchd has no relay transport
([D-012](docs/decisions.md)) and needs a TLS proxy or Tailscale Serve in front. The apps treat
lnxbenchd as a Mac, so nothing it offers is hidden from them.

## How it works

- **The client is unchanged.** lnxbenchd works with the official Workbench
  builds for Mac and iPhone. You pair with a link in the same format a Mac
  hands out: `bench://pair?host=<name>&token=<token>`.
- **Same protocol.** The client opens `wss://<host>/ws` and sends JSON frames.
  lnxbenchd answers with what a Mac would send (`welcome`, snapshots,
  transcripts). Requests that only make sense on a Mac, such as simulators or
  dictation, get a polite `problem` message instead.
- **Agents in real terminals.** Like Workbench on the Mac, lnxbenchd runs each
  agent in a terminal: a tmux session on lnxbenchd's own tmux server
  (`tmux -L lnxbenchd`, never your default one). The agent reports what it's
  doing through the same hooks Workbench gives it, and lnxbenchd reads its
  screen and transcript and sends keystrokes. You can look in yourself:
  `tmux -L lnxbenchd attach -t bench-<session id>`, or from Workbench 0.21
  on the Mac, show a tab's terminal and type into it there. Tabs keep
  running when lnxbenchd restarts.
- **Upstream code, kept in step.** The protocol types and the transcript
  parsing are copied from upstream's `BenchKit` into `Sources/BenchCore`,
  with small fixes for Linux. `make drift` shows what upstream has changed
  since the copy.

## Requirements

- Linux, x86_64 or aarch64
- Swift 6.4 (the version is pinned in `.swift-version`;
  [swiftly](https://www.swift.org/install/linux/) picks it up)
- A host name with a valid TLS certificate. The app connects only over
  `wss://` and checks the certificate normally, so put lnxbenchd behind a
  reverse proxy such as Caddy or nginx, or behind Tailscale Serve.
- tmux 3.2 or later
- Claude Code installed and signed in for the user lnxbenchd runs as

## Installing

The full walk-through, with a check after each step, proxy examples
(Caddy, nginx, Tailscale Serve, Docker) and troubleshooting, is
[`docs/setup.md`](docs/setup.md). Agents setting it up for someone: see
[`AGENTS.md`](AGENTS.md). In short:

From a [release](https://github.com/dvdlite/lnxbenchd/releases): download
the binary for your machine (`lnxbenchd-<version>-linux-x86_64` or
`-aarch64`), `lnxbenchd.service` and `SHA256SUMS`, check them with
`sha256sum -c --ignore-missing SHA256SUMS`, and install them:

```sh
install -Dm755 lnxbenchd-<version>-linux-<arch> ~/.local/bin/lnxbenchd
install -Dm644 lnxbenchd.service ~/.config/systemd/user/lnxbenchd.service
systemctl --user daemon-reload
```

From source: `make install` does both (see [Building](#building)).

## Running

```sh
mkdir -p ~/.config/lnxbenchd
cp config.example.toml ~/.config/lnxbenchd/config.toml   # then edit it
systemctl --user enable --now lnxbenchd
loginctl enable-linger "$USER"        # keep it running without a login session
lnxbenchd pair --device my-mac        # prints a bench://pair link for that device
lnxbenchd pair --device iphone --qr   # the same as a QR code, for the iPhone app to scan
lnxbenchd notify-test                 # a test notification to phones that turned them on
lnxbenchd dashboard counts            # what the iPhone's lock screen dashboard shows: off, counts, full
lnxbenchd doctor                      # checks this host: config, git, tmux, claude, ImageMagick
lnxbenchd devices                     # who is paired
lnxbenchd revoke my-mac               # unpair; its connection drops within seconds
```

In Workbench on the Mac, open the window for adding another Mac and paste
the link. Then add projects from there: the **+** next to the host's
Projects heading opens "Add a Project on <host>", which browses the host's
folders. Pick one and choose Add This Folder. Right-click a project for the
rest: Rename, icons (Choose Icon…, or Ask an Agent to Set Icon), Send
Notifications to iPhone, and Remove from Workbench, which closes its tabs and
leaves the folder alone. Worktrees made outside Workbench show under their
project too, and can be hidden.

Projects can also be managed from a shell on the host, or by editing
`config.toml` (the `[[project]]` blocks in `config.example.toml`); a running
lnxbenchd picks up project changes within seconds either way:

```sh
lnxbenchd project add ~/src/app       # offer a folder to Workbench (--name to rename it)
lnxbenchd project remove app          # by path or name; the folder is left alone
lnxbenchd project                     # list them
```

Other settings in `config.toml` need a restart.

## Building

```sh
make build    # swift build (fetches the tree-sitter grammars first)
make test     # swift test, including upstream's recorded transcript fixtures
make check    # swift format lint (lnxbenchd's own code) and a build with warnings as errors
make format   # swift format, lnxbenchd's own code; copied upstream code stays as copied
make release  # static binaries for x86_64 and aarch64 Linux in dist/, with SHA256SUMS
make drift    # what upstream Workbench changed since BenchCore was copied
              # (UPSTREAM_DIR=<workbench checkout>, default ../workbench)
make grammars # the tree-sitter grammars for code colors, into Sources/Grammars/
make licenses # every package's LICENSE and NOTICE into Licenses/packages/
```

Every build target fetches the grammars first (`scripts/grammars.py`):
17 tarballs from GitHub, each at a pinned commit and checked against its
SHA-256, about 7 MB, kept out of git. A plain `swift build` needs `make
grammars` once before it.

`make release` needs Swift's Static Linux SDK for the pinned Swift version.
Its URL and checksum are on swift.org's Linux install page; check the
signature too:

```sh
swift sdk install <static-linux artifactbundle URL> --checksum <checksum>
```

The binaries need nothing installed on the host but tmux, git and Claude
Code (and ImageMagick, optionally). `lnxbenchd doctor` checks a host.

## Security

Anyone holding a pairing token can start agents and approve their tool
calls, which means running code as the host's user. **Treat a token like an
SSH key.** lnxbenchd issues one token per device, stores the tokens hashed
and compares them in constant time, slows down repeated failed logins (a
wrong token from a throttled address waits; paired devices are never
locked out), and keeps file
access inside the configured projects: diffs only for a project's own
changes, files only from its list and never through a symlink that leads
out. A paired Mac can also save files from that list (Workbench's file
tab), browse folder names in the host's home and beyond, and add a folder
as a project.
Don't expose lnxbenchd beyond a network you trust, and let only your
TLS proxy reach its port. To report a security problem, see `SECURITY.md`.

Phone notifications go out through Workbench's own push relay
(`workbench-push.vercel.app`), sealed so the relay sees no text; the lock
screen dashboard can't be sealed, so it defaults to counts only. Set
`push_relay = "off"` to send nothing there. More in `docs/design.md`.

## Roadmap

1. ✅ Upstream's `BenchKit` core builds and passes its tests on Linux
2. ✅ Spike: answer `hello` with `welcome` and a project list, per-device
   tokens, paired with the stock Mac app
3. Sessions: agents in terminals, transcript streaming, replies and
   approvals (under way: Claude Code tabs, resuming past conversations and
   agents on their own branch (git worktrees) and pictures work; Claude
   Code only, no Codex: D-007)
4. ✅ Changes, diffs and files: the Changes panel, diffs, the base
   branch, code review and the file browser, with code colored by
   tree-sitter in 18 languages
5. The iPhone app (under way: pairing by QR code, sealed notifications)
6. Static release binaries (✅ x86_64 and aarch64), more hosts

## Layout

| Path | What |
|------|------|
| `Sources/BenchCore/` | Copied from upstream `BenchKit`, with Linux fixes. Provenance is in `UPSTREAM.md` |
| `Sources/BenchServer/` | The server: config, devices, projects, sessions, tmux, connections |
| `Sources/BenchServer/Upstream/` | Copied from upstream's Mac app: terminal drivers, hooks, state reading, transcript streaming. Provenance is in `UPSTREAM.md` |
| `Sources/BenchSyntax/` | Code colors: tree-sitter, the language table, the highlight queries (`Queries.swift`, written by `scripts/grammars.py`) |
| `Sources/Grammars/` | The tree-sitter grammars, fetched by `make grammars` (not in git) |
| `Sources/lnxbenchd/` | The command-line tool |
| `Tests/BenchServerTests/` | lnxbenchd's own tests, including WebSocket round trips |
| `contrib/` | The systemd user unit |
| `Tests/BenchCoreTests/` | Upstream's tests and fixtures |
| `scripts/` | Drift check, grammar and licence collection, other tools |
| `Licenses/` | Licences of everything lnxbenchd builds in (see Licence) |
| `docs/` | `setup.md` (installing, step by step), `design.md` (how it works, what was learned), `decisions.md` (what's settled and why) |
| `AGENTS.md` | For coding agents: setting it up for someone, or changing it |

## Licence

lnxbenchd is MIT, see `LICENSE.md`.

### Acknowledgements

lnxbenchd is built on other people's work. Their licences are in this
repository; a copy of lnxbenchd should go out with `LICENSE.md` and
the `Licenses/` folder.

**Workbench**, © 2026 Matt Birchler, MIT (`Licenses/workbench.txt`). lnxbenchd speaks
its companion protocol and carries copies of its code: `Sources/BenchCore`
and `Tests/BenchCoreTests` (from BenchKit), `Sources/BenchServer/Upstream`
and `Tests/BenchServerTests/Upstream` (from the Mac app: terminal drivers,
hooks, transcript and git reading), and `Sources/BenchSyntax/SyntaxColors.swift`
(the Mac app's code colors, ported). Every copy and change is recorded in
the `UPSTREAM.md` files.

**Swift packages** (`Licenses/packages/`, one file each with its LICENSE and
any NOTICE; `make licenses` refreshes them):

| Package | Licence | Used for |
|---|---|---|
| [Hummingbird](https://github.com/hummingbird-project/hummingbird), [hummingbird-websocket](https://github.com/hummingbird-project/hummingbird-websocket), [swift-websocket](https://github.com/hummingbird-project/swift-websocket), [compress-nio](https://github.com/adam-fowler/compress-nio) | Apache-2.0 | the HTTP and WebSocket server |
| [SwiftNIO](https://github.com/apple/swift-nio) (with llhttp, MIT), [swift-nio-extras](https://github.com/apple/swift-nio-extras), [swift-nio-http2](https://github.com/apple/swift-nio-http2), [swift-nio-ssl](https://github.com/apple/swift-nio-ssl), [swift-nio-transport-services](https://github.com/apple/swift-nio-transport-services) | Apache-2.0 | networking |
| [swift-crypto](https://github.com/apple/swift-crypto) (with BoringSSL) | Apache-2.0 | token hashing, sealed notifications |
| [swift-argument-parser](https://github.com/apple/swift-argument-parser), [swift-log](https://github.com/apple/swift-log) | Apache-2.0 | the command line, logging |
| [swift-http-types](https://github.com/apple/swift-http-types), [swift-http-structured-headers](https://github.com/apple/swift-http-structured-headers), [async-http-client](https://github.com/swift-server/async-http-client), [swift-service-lifecycle](https://github.com/swift-server/swift-service-lifecycle), [swift-service-context](https://github.com/apple/swift-service-context), [swift-distributed-tracing](https://github.com/apple/swift-distributed-tracing), [swift-metrics](https://github.com/apple/swift-metrics), [swift-configuration](https://github.com/apple/swift-configuration), [swift-certificates](https://github.com/apple/swift-certificates), [swift-asn1](https://github.com/apple/swift-asn1), [swift-collections](https://github.com/apple/swift-collections), [swift-algorithms](https://github.com/apple/swift-algorithms), [swift-async-algorithms](https://github.com/apple/swift-async-algorithms), [swift-atomics](https://github.com/apple/swift-atomics), [swift-numerics](https://github.com/apple/swift-numerics), [swift-system](https://github.com/apple/swift-system) | Apache-2.0 | pulled in by the packages above |
| [TOMLDecoder](https://github.com/dduan/TOMLDecoder) | MIT | reading `config.toml` |
| [swift-qrcode-generator](https://github.com/fwcd/swift-qrcode-generator) | MIT | `lnxbenchd pair --qr` |
| [SwiftTreeSitter](https://github.com/ChimeHQ/SwiftTreeSitter) | BSD-3-Clause | code colors |
| [tree-sitter](https://github.com/tree-sitter/tree-sitter) | MIT | code colors |

**tree-sitter grammars** (`Licenses/grammars/`, all MIT): bash, C, CSS,
Dockerfile, Go, go.mod, HTML, JavaScript, JSON, Markdown, Python, Rust, SQL,
Swift, TOML, TypeScript/TSX and YAML, from their projects' repositories at
the commits listed in `scripts/grammars.py`. Their highlight queries are
embedded in `Sources/BenchSyntax/Queries.swift`.

**The static release binaries** also contain what Swift's Static Linux SDK
links in: the Swift runtime and Foundation (Apache-2.0 with the Runtime
Library Exception), ICU (Unicode License v3), LLVM's libc++ and libunwind
(Apache-2.0 with LLVM Exceptions), musl (MIT), libcurl (curl licence),
BoringSSL (Apache-2.0/OpenSSL), zlib and mimalloc (MIT). Details and texts:
`Licenses/static-linux-sdk/`.

lnxbenchd is an independent project, not affiliated with or endorsed by
Workbench or its author.

## Built with Claude

lnxbenchd was built with the help of Claude, Anthropic's AI model, working
in [Claude Code](https://claude.com/claude-code). Claude wrote most of the
code, tests and documentation, under the direction of the maintainer, who
set the goals, made the decisions recorded in `docs/decisions.md`, and
tested each step against the real Workbench apps. Commits Claude worked on
say so in a `Co-Authored-By` line.
