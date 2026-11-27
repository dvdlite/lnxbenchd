# Security

A paired device can start Claude Code agents and approve their tool calls
on the host, so a weakness in lnxbenchd can mean running code as the host's
user. Please report one privately: use GitHub's **Report a vulnerability**
(the repository's Security tab), not a public issue.

Worth reporting: anything that gets past the token check, the throttling,
the project scoping (files or diffs outside a configured project, symlink
escapes), or leaks a token or notification text.

lnxbenchd is a personal project maintained in spare time; there's no
service-level promise, but security reports are read first. Fixes go into
the next release, and the newest release is the only one supported.

Out of scope: Workbench itself (report those upstream), and setups that
expose lnxbenchd's plain `ws://` port beyond its TLS proxy.
