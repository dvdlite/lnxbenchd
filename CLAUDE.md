# lnxbenchd — CLAUDE.md

**lnxbenchd** is a headless Linux server for [Workbench](https://github.com/mattbirchler/workbench), Matt Birchler's Mac app for running Claude Code agents. Workbench can already show agents running on *another Mac*. lnxbenchd speaks that same remote protocol, so agents on **Linux hosts** show up in the stock Workbench on the Mac and in its iPhone app, next to remote Macs.

Setting it up on a host for someone? Follow `docs/setup.md` with the rules in `AGENTS.md`. Changing the code? Read `docs/design.md` before working: how Workbench works, how lnxbenchd copies it, the connections and the security model. Decisions are in `docs/decisions.md`. A local `CLAUDE.local.md` (not in git) may add a deployment's own hosts and notes; keep those out of this repo.

## Ground rules

1. **Never change the Workbench apps.** Everything happens in lnxbenchd, so the stock Mac and iPhone apps, whether the official builds or upstream source, work with it unchanged. If something seems to need an app change, find a server-side way or bring it to the maintainer. Workbench moves fast, and this rule keeps us out of a permanent merge treadmill (D-003).
2. **Look like a Mac to the app.** lnxbenchd must send exactly what the app decodes (`welcome`, snapshots, transcripts) and answer every request, with a `problem` message for things Linux can't do. Read the client side (`BenchKit/Sources/BenchKit/UI/CompanionClient.swift`) before choosing what to send.
3. **Public and standalone.** This repo is public. Nothing deployment-specific goes in it: no real host names, addresses, paths, people or networks, in code, tests, docs or commit messages. Use examples (`bench.example.com`, `10.0.0.9`, `buildbox`). Keep secrets out of git entirely.
4. **Security first.** A pairing token can run code as the host's user, so treat it like an SSH key (`docs/design.md` → Security). Per-device tokens, constant-time checks, throttling and project scoping stay in place.

## Upstream (read-only)

Keep a checkout of upstream Workbench next to this one (`../workbench`, a plain clone of `mattbirchler/workbench`); `make drift` reads it (`UPSTREAM_DIR` to change that). It's the source of truth for the protocol and agent behaviour. Key files:
- `BenchKit/Sources/BenchKit/CompanionProtocol.swift`: the protocol
- `Bench/Companion/`: the Mac's server side
- `Bench/Agents/`, `Bench/Terminal/`: how agents are driven
- `BenchKit/Tests/…/Fixtures`, `BenchTests/Screens`: recorded sessions and screens

Never commit in the upstream checkout.

## Development stack

- **Language: Swift on Linux** (D-001). Swift is what lets us copy upstream's protocol, transcript parsing and terminal drivers instead of re-implementing them.
- **Layout (SwiftPM):**
  - `Sources/BenchCore/`: code **copied from upstream** BenchKit and fixed for Linux. Keep it apart from our own code and keep each file's original header. `Sources/BenchCore/UPSTREAM.md` records the upstream commit it came from and every local change.
  - `Sources/BenchServer/`: the server. `Sources/BenchServer/Upstream/` holds code copied from upstream's Mac app, with its own `UPSTREAM.md`.
  - `Sources/BenchSyntax/`: code colors (tree-sitter).
  - `Sources/lnxbenchd/`: the command-line tool.
  - `Tests/`: our own tests, plus upstream's fixtures (copied with the same provenance note).
- **Libraries:** Hummingbird and its WebSocket support, swift-crypto in place of CryptoKit, SwiftTreeSitter and 17 tree-sitter grammars for code colors (D-008; `make grammars` fetches them into `Sources/Grammars/`, not in git), swift-argument-parser and swift-log. Pin versions in `Package.resolved` and commit it.
- **Toolchain:** pinned in `.swift-version` (swiftly picks it up). Non-login shells need `. ~/.local/share/swiftly/env.sh`. Fallback: the official `swift` container image of the same minor version.
- **Release binaries:** static, from the Static Linux SDK (musl), for **x86_64** and **aarch64**, so nothing but tmux, git and Claude Code needs installing on a host.
- **Makefile targets:** `build`, `test`, `check` (`swift format` lint, warnings as errors), `format`, `drift`, `grammars`, `licenses`, `release`, `install`.
- **Versions:** `YYYY.MM.DD` (`-2`, `-3` for more the same day), in `LnxbenchdVersion` (`Sources/BenchServer/Server.swift`), shown by `lnxbenchd --version` and sent as the `welcome`'s `appVersion`.
- **Tests:** transcript parsing and screen reading against upstream's recorded fixtures; protocol round trips (encode in lnxbenchd, decode with the copied client types); token handling (per-device, revoke, constant-time, throttle); path scoping (no `..`, no symlink escapes). `LNXBENCHD_REAL_CLAUDE=1 swift test --filter RealClaude` runs a short check against the real Claude Code (it costs plan usage).

## Running on a host

- **A systemd user unit** (`contrib/lnxbenchd.service`), not a container: agents need the user's `~/.claude`, git credentials and ssh keys. `loginctl enable-linger` keeps it running without a login.
- **PATH:** systemd user units don't have `~/.local/bin` in PATH, where Claude Code installs itself; the unit sets it.
- **Files:** binary `~/.local/bin/lnxbenchd`; config `~/.config/lnxbenchd/config.toml`; state `~/.local/state/lnxbenchd/` (mode 700: paired devices with tokens **hashed**, the session index, hook state).
- **Terminals:** tmux on **lnxbenchd's own server socket** (`tmux -L lnxbenchd`, configurable). Never list, attach to or kill sessions in the user's default tmux server.
- **Listening:** port **48800** by default (upstream's Mac port), plain `ws://`, only where the TLS proxy in front can reach it.

## Working rules

- **Never print secrets:** pairing tokens, `.env` values, API keys, not even partially. `lnxbenchd pair` prints a link because that is its job; run it only when asked, and never put a link in git, logs or docs.
- **Don't disturb real agents.** For tests use a separate `HOME`/`CLAUDE_CONFIG_DIR` or throwaway projects, never live sessions in `~/.claude/projects`. Starting real Claude agents costs plan usage, so keep test runs short and say when you do it.
- **Upstream code:** MIT. Keep the copyright and licence notice with copied files (`Licenses/workbench.txt` and headers), and record every copy in `UPSTREAM.md`. Mark each local change in copied files with a `// lnxbenchd:` comment. Linux fixes may go upstream as pull requests, but nothing may depend on them.
- **Licences:** anything new that lnxbenchd builds in goes in README → Acknowledgements and `Licenses/` (`make licenses` for Swift packages).
- **Decisions:** settled ones are in `docs/decisions.md`; ask the maintainer before settling an open one, and record the answer there.
