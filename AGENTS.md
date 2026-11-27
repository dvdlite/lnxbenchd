# AGENTS.md

For coding agents working in or with this repo. Two jobs, two guides:

- **Setting lnxbenchd up on a host for someone:** follow `docs/setup.md`
  step by step, running each step's check before the next. The rules below
  apply throughout.
- **Changing lnxbenchd itself:** read `CLAUDE.md` (ground rules, stack,
  layout, working rules), then `docs/design.md` (how it works and what was
  learned) and `docs/decisions.md` (what's settled and why). Don't reopen a
  settled decision without asking the maintainer.

## Rules when setting it up

- **Pairing links and tokens are credentials.** A token lets its holder run
  code as the host's user. Never print one into a log, a file, a commit, a
  chat summary or a ticket. Let the person run `lnxbenchd pair` themselves,
  or hand the link to them directly and nowhere else. The same goes for
  `.env` values and API keys you come across.
- **Ask before exposing anything.** Which network may reach the host, the
  DNS name, the proxy and firewall rules are the person's decisions. Never
  put lnxbenchd's port (48800) on a public interface; only the TLS proxy
  reaches it.
- **Ask before turning on notifications through the relay.** Phone
  notifications go through Workbench's public relay (sealed; the lock
  screen dashboard isn't, see `config.example.toml`). `push_relay = "off"`
  keeps everything on the host.
- **Projects are scoped.** Only folders listed in `config.toml` are offered.
  The person normally adds them from Workbench on the Mac (`docs/setup.md`,
  step 6); when you add them for them, use `lnxbenchd project add`, and only
  the folders they name, never their whole home folder.
- **Don't disturb running agents.** lnxbenchd's tabs live on its own tmux
  server (`tmux -L lnxbenchd`). Never touch the user's default tmux server,
  and don't kill lnxbenchd's tabs; a restart of lnxbenchd leaves them
  running.
- **Starting a real Claude agent costs the person's plan usage.** Say so
  before doing it to test, and keep it short.
- **Don't change the Workbench apps** (D-003). If something seems to need
  an app change, it's a question for the maintainer.

## Where things are

| | |
|---|---|
| Binary | `~/.local/bin/lnxbenchd` (`--version`, `doctor`, `help`) |
| Config | `~/.config/lnxbenchd/config.toml` (annotated example: `config.example.toml`) |
| State | `~/.local/state/lnxbenchd/` (paired devices, hashed tokens; mode 700) |
| Service | `systemctl --user status lnxbenchd`, `journalctl --user -u lnxbenchd` |
| Agent terminals | `tmux -L lnxbenchd ls` |
