#!/usr/bin/env bash
# Lists what upstream Workbench changed since the commit BenchCore was copied
# from (Sources/BenchCore/UPSTREAM.md): the copied files, new upstream files,
# the companion protocol and its protocolVersion.
#
# UPSTREAM_DIR points at a checkout of https://github.com/mattbirchler/workbench
# (default: ../workbench). It is only read; fetch it first to see the latest.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
upstream=${UPSTREAM_DIR:-$here/../workbench}
base=$(grep -oE 'Upstream commit: [0-9a-f]{40}' "$here/Sources/BenchCore/UPSTREAM.md" | awk '{print $3}')
[ -n "$base" ] || { echo "no upstream commit in UPSTREAM.md" >&2; exit 2; }
git -C "$upstream" cat-file -e "$base^{commit}" 2>/dev/null || { echo "$upstream doesn't have $base; fetch it" >&2; exit 2; }
head=$(git -C "$upstream" rev-parse HEAD)
src=BenchKit/Sources/BenchKit
tests=BenchKit/Tests/BenchKitTests

echo "BenchCore copied from ${base:0:12}; upstream checkout is at ${head:0:12}"
if [ "$base" = "$head" ]; then echo "No drift."; exit 0; fi
echo

paths=()
for f in "$here"/Sources/BenchCore/*.swift; do
  b=$(basename "$f"); git -C "$upstream" cat-file -e "$base:$src/$b" 2>/dev/null && paths+=("$src/$b")
done
for f in "$here"/Tests/BenchCoreTests/*.swift; do
  b=$(basename "$f"); git -C "$upstream" cat-file -e "$base:$tests/$b" 2>/dev/null && paths+=("$tests/$b")
done
paths+=("$tests/Fixtures" "$tests/Goldens")

echo "== Copied files changed upstream"
git -C "$upstream" diff --stat "$base" "$head" -- "${paths[@]}" || true
echo
echo "== Files added or removed upstream (BenchKit sources and tests, not UI/)"
git -C "$upstream" diff --name-status "$base" "$head" -- "$src" "$tests" \
  | awk '$1 ~ /^[ADR]/' | grep -v "$src/UI/" || echo "(none)"
echo
echo "== protocolVersion"
for rev in "$base" "$head"; do
  printf '%s: ' "${rev:0:12}"
  git -C "$upstream" show "$rev:$src/CompanionProtocol.swift" | grep -m1 -E 'companionProtocolVersion *(: *Int)? *=' | sed 's/^ *//'
done
echo
echo "== Mac server side (Bench/Companion), for reference"
git -C "$upstream" diff --stat "$base" "$head" -- Bench/Companion || true
