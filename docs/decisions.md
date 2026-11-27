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
keeps its own notice (`LICENSE-workbench`). Published as lnxbenchd (D-009).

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
