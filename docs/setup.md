# Setting up lnxbenchd

From nothing to a Linux host listed in Workbench on your Mac and iPhone.
Each step ends with a check; don't go on until it passes. Agents doing this
for someone: read `AGENTS.md` first.

## 0. What you need

- A Linux host (x86_64 or aarch64) where you can log in as the user the
  agents should run as. lnxbenchd runs as that user, not as root.
- On that host: **tmux 3.2+**, **git**, and **Claude Code** installed and
  signed in for that user (`claude` works in a normal login shell).
  ImageMagick is optional (picture previews and odd picture formats).
- A **name for the host with a valid TLS certificate**, served by a TLS proxy
  in front of lnxbenchd (step 3). The Workbench apps only connect over
  `wss://` and check the certificate normally; self-signed certificates and
  plain `ws://` don't work (D-005).
- **Workbench** on the Mac, 0.10.2 or later (earlier versions can't add
  projects from the Mac; see step 6, From the host), and optionally the
  Workbench iPhone app.
- A network path from the Mac and phone to that name. Keep it private: a
  LAN, a tailnet, or an IP allowlist. A pairing token runs code as the host's
  user.

Check:

```sh
tmux -V                                # 3.2 or later
git --version
bash -lic 'command -v claude'          # found from a login shell
```

## 1. Install the binary

**From a release** (nothing else to install): from the
[releases page](https://github.com/dvdlite/lnxbenchd/releases), download
`lnxbenchd-<version>-linux-<arch>` (`x86_64` or `aarch64`, see `uname -m`),
`lnxbenchd.service`, `config.example.toml` and `SHA256SUMS`, then

```sh
sha256sum -c --ignore-missing SHA256SUMS
install -Dm755 lnxbenchd-<version>-linux-<arch> ~/.local/bin/lnxbenchd
install -Dm644 lnxbenchd.service ~/.config/systemd/user/lnxbenchd.service
systemctl --user daemon-reload
```

**From source** (Swift 6.4, see README → Building): `make install` builds,
installs `~/.local/bin/lnxbenchd` and the user unit, and reloads systemd.

Check: `~/.local/bin/lnxbenchd --version` prints a version.

## 2. Configure

```sh
mkdir -p ~/.config/lnxbenchd
cp config.example.toml ~/.config/lnxbenchd/config.toml
chmod 600 ~/.config/lnxbenchd/config.toml
```

Set at least:
- `public_host`: the name from step 0, exactly as clients will use it (it
  goes into the pairing link). No scheme, no path. A port is fine when
  the proxy can't have 443 (`bench.example.com:5443`); Open Shell then
  needs Workbench 0.17 or later, or the ssh alias under Troubleshooting.
- `listen`: where the proxy reaches lnxbenchd (step 3). Default
  `127.0.0.1:48800`.
- `trusted_proxies`: the proxy's address(es) as lnxbenchd sees them, so logs
  and throttling see real client addresses.

Leave projects out for now: you'll add them from Workbench in step 6.

Optional, with the reasons in `config.example.toml`: `name`, `push_relay`
(phone notifications; `"off"` sends nothing out), `dashboard`,
`trust_project_folders` (say yes to Claude Code's "trust this folder?" for
you), `[[shortcut]]` and `dev_button` (commands the apps can start, like a
dev server), `claude_command`, `tmux_socket`, `state_dir`.

Check: `lnxbenchd doctor`. Every line should be ✓ (ImageMagick may be ✗;
it's optional; "projects: none yet" is fine). It checks the config, the state folder, each project, git,
a tmux round trip, `claude` from the login shell, and the code-color
grammars.

## 3. Put a TLS proxy in front

lnxbenchd speaks plain WebSocket on `/ws`; the proxy terminates TLS for
`public_host` and forwards everything. Pick one.

**Caddy** (gets the certificate itself; WebSockets need nothing extra):

```
bench.example.com {
	reverse_proxy 127.0.0.1:48800
}
```

`trusted_proxies = ["127.0.0.1"]`.

**nginx** (certificate from elsewhere):

```nginx
server {
    listen 443 ssl;
    server_name bench.example.com;
    ssl_certificate     /etc/ssl/bench.example.com/fullchain.pem;
    ssl_certificate_key /etc/ssl/bench.example.com/privkey.pem;
    location / {
        proxy_pass http://127.0.0.1:48800;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 1h;
    }
}
```

**Tailscale Serve** (only on a tailnet that issues HTTPS certificates, such
as Tailscale's own; Headscale doesn't): `tailscale serve --bg 48800`, and
`public_host` is the machine's `<name>.<tailnet>.ts.net`.

**Proxy in Docker:** it can't reach `127.0.0.1` on the host. Set `listen`
to the Docker network's gateway address (for example `172.17.0.1:48800`),
proxy to that address, and put the proxy container's address in
`trusted_proxies`. Where the host has a firewall, allow port 48800 only from
the proxy. If the proxy also sits behind a Tailscale subnet router, see
`docs/design.md` → Things learned the hard way (SNAT).

Keep port 48800 itself off any public interface: the proxy is the only
thing that should reach it.

## 4. Start it

```sh
systemctl --user enable --now lnxbenchd
loginctl enable-linger "$USER"     # keeps it running without a login session
```

Check:
- `systemctl --user is-active lnxbenchd` prints `active`, and
  `journalctl --user -u lnxbenchd -n 5` shows `listening on <listen>`.
- From the Mac: `curl -sS -o /dev/null -w '%{http_code}\n' https://bench.example.com/ws`
  prints `404`: that is lnxbenchd answering a request that isn't a
  WebSocket upgrade, so TLS, the proxy and lnxbenchd all work. A TLS error
  is the certificate or name; `502` means the proxy can't reach `listen`.

## 5. Pair the Mac

On the host:

```sh
lnxbenchd pair --device my-mac
```

It prints a `bench://pair?host=…&token=…` link. **That link is the
device's credential**: copy it straight into Workbench on the Mac (the
window for adding another Mac), and don't paste it anywhere else.

Check: the host shows up in Workbench's sidebar (with no projects yet), and
`lnxbenchd devices` lists `my-mac`. The journal logs `device=my-mac
connected`.

## 6. Add projects

Workbench only sees the folders you add as projects; nothing else on the
host is offered.

**From Workbench on the Mac** (the usual way): in the sidebar, click the
**+** next to the host's Projects heading. "Add a Project on <host>" browses
the host's folders (or type a path); pick one and click **Add This Folder**.
lnxbenchd checks it's a folder, writes it to `config.toml`, and the project
appears right away.

Right-click a project in the sidebar for the rest, all written back on the
host:
- **Rename…** and **Use Folder Name**: the project's `name` in `config.toml`.
- **Choose Icon…**, **Reset Icon**, **Ask an Agent to Set Icon**: the icon
  is `.bench/icon.png` (or another image format) in the project folder.
  Without one, lnxbenchd uses an Xcode app icon or a web logo it finds in the
  project. A reset icon goes to the trash (`~/.local/share/Trash`).
- **Send Notifications to iPhone**: on for every project unless you turn it
  off here (D-014).
- **Remove from Workbench on <host>…**: out of `config.toml`, with its tabs
  closed. The folder stays.
- Worktrees made outside Workbench (in a terminal, or by Claude Code) show
  under their project; **Remove from Sidebar** hides one, and **Show Hidden
  Worktrees** on the project brings them back.

**From the host** (scripts, or Workbench versions before 0.10.2):

```sh
lnxbenchd project add ~/src/app          # --name "App" to show another name
lnxbenchd project remove app             # by path or name; the folder is left alone
lnxbenchd project                        # list them
```

Or edit the `[[project]]` blocks in `~/.config/lnxbenchd/config.toml` by
hand (the format is in `config.example.toml`). Both keep the rest of the
file as written, and a running lnxbenchd picks up project changes within a
few seconds; no restart needed.

Check: the project shows in Workbench's sidebar under the host, and
`lnxbenchd project` lists it.

## 7. Pair the iPhone (optional)

```sh
lnxbenchd pair --device iphone --qr
```

Scan the QR code with the Workbench iPhone app. Notifications only start
once they're turned on in the phone app's own settings. Then:

```sh
lnxbenchd notify-test
```

Check: the test notification arrives.

## 8. Use it

Start a Claude Code agent from Workbench on one of the projects. You can
watch it in its terminal too: `tmux -L lnxbenchd ls`, then
`tmux -L lnxbenchd attach -t bench-<id>` (detach with Ctrl-b d; don't
type into a tab the app is driving).

## Upgrading

Install the new binary over the old one (write it next to it and `mv` it
over, so a running copy isn't overwritten), then
`systemctl --user restart lnxbenchd` and `lnxbenchd doctor`. Agent tabs keep
running through a restart; clients reconnect on their own.

## Unpairing and removing

- `lnxbenchd revoke <device>`: that device's connections drop within
  seconds; the others stay paired. `lnxbenchd pair --device <name>
  --replace` gives a device a new token.
- Removing: `systemctl --user disable --now lnxbenchd`, then delete
  `~/.local/bin/lnxbenchd`, the unit, `~/.config/lnxbenchd` and
  `~/.local/state/lnxbenchd` (paired devices, hashed tokens). Agent tabs
  still running: `tmux -L lnxbenchd kill-server`.

## Troubleshooting

| Symptom | Look at |
|---|---|
| Workbench says the connection was lost or can't connect | `curl` from step 4 from that device; certificate and name; the proxy's log; is the device on the network the proxy allows? |
| Connects, then "rejected" | the token: pair again with `--replace`. The journal shows the refusal. |
| Every client logged as the proxy's address | `trusted_proxies`; with Docker and a Tailscale subnet router, SNAT (`docs/design.md`) |
| Agents won't start, or start signed out | `lnxbenchd doctor` (claude from `bash -lic`, and its login); `claude_command`. Signed out: run `claude auth login` in a terminal on the host (`/login` can't be sent from Workbench) |
| Open Shell in Workbench lands on another machine | it runs `ssh -t <public_host>`: point that name at the host itself, or add a `Host` alias in the Mac's ssh config |
| Open Shell says "Could not resolve hostname bench.example.com:5443" | Workbench before 0.17 passes `public_host` to ssh with its port: update Workbench, or add an alias to `~/.ssh/config` **on the Mac**: `Host bench.example.com:5443`, then `HostName bench.example.com` and `Port 22` (`User` if the account names differ; `HostKeyAlias <name>` to reuse a key the Mac already trusts under another name) |
| No phone notifications | turned on in the phone app? `push_relay` not `"off"`? `lnxbenchd notify-test` |
| A new tab stays "starting", or says something in its terminal is waiting | attach with the command it shows and look: a question Claude Code asks before it starts. Ones lnxbenchd can read come to the app as a question card; the trust question can be answered for you with `trust_project_folders` |
| A command like `/usage` is refused | expected: it opens a full-screen panel in Claude Code; run it in the terminal (`tmux -L lnxbenchd attach`) |
