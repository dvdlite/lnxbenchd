#!/usr/bin/env python3
"""Collects the licences of everything lnxbenchd builds in, into Licenses/.

    scripts/licenses.py    (make licenses; after swift package resolve)

- Licenses/packages/: each Swift package in Package.resolved, its LICENSE
  and NOTICE files (Apache-2.0 asks for NOTICE files to go along), plus
  licences of code those packages vendor (llhttp in swift-nio).
- Licenses/grammars/: written by scripts/grammars.py --queries.
- Licenses/static-linux-sdk/: what the Static Linux SDK links into the
  release binaries; the SDK carries no licence files, so these are the
  projects' own, fetched once and kept (see the README in that folder).
"""
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHECKOUTS = os.path.join(ROOT, ".build", "checkouts")
OUT = os.path.join(ROOT, "Licenses", "packages")

# Licences inside packages, for code they vendor.
VENDORED = {"swift-nio": ["Sources/CNIOLLHTTP/LICENSE"]}


def main():
    with open(os.path.join(ROOT, "Package.resolved")) as f:
        pins = json.load(f)["pins"]
    folders = {name.lower(): name for name in os.listdir(CHECKOUTS)} if os.path.isdir(CHECKOUTS) else {}
    os.makedirs(OUT, exist_ok=True)
    for old in os.listdir(OUT):
        os.remove(os.path.join(OUT, old))
    missing = []
    for pin in sorted(pins, key=lambda p: p["identity"]):
        identity = pin["identity"]
        folder = folders.get(identity)
        state = pin["state"]
        version = state.get("version") or state.get("revision", "")[:12]
        if not folder:
            missing.append(identity)
            continue
        path = os.path.join(CHECKOUTS, folder)
        names = sorted(n for n in os.listdir(path) if n.upper().startswith(("LICENSE", "LICENCE", "NOTICE", "COPYING")))
        names += VENDORED.get(folder, [])
        if not names:
            missing.append(identity)
            continue
        with open(os.path.join(OUT, f"{identity}.txt"), "w", encoding="utf-8") as out:
            out.write(f"{pin['location']} {version}\n")
            for name in names:
                with open(os.path.join(path, name), encoding="utf-8", errors="replace") as f:
                    out.write(f"\n===== {name} =====\n\n{f.read()}")
    print(f"wrote {len(pins) - len(missing)} packages to {OUT}")
    if missing:
        sys.exit(f"no licence found for: {', '.join(missing)} (swift package resolve first?)")


if __name__ == "__main__":
    main()
