#!/bin/bash
# Fresh-clone gate — the local replacement for the deleted GitHub CI (s112).
# Clones HEAD into a temp dir and builds + tests the CLONE, which catches the
# one failure the in-place checks cannot: a file that exists in the working
# tree but was never committed, so a clean checkout does not compile.
# Run at /session close after the commit, before the push.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/visualizer-fresh-clone.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

echo "==> Fresh-clone gate: cloning HEAD ($(git -C "$repo_root" rev-parse --short HEAD)) into $tmp/clone"
git clone --quiet --no-local "$repo_root" "$tmp/clone"

echo "==> swift build (fresh clone)"
(cd "$tmp/clone" && swift build)

echo "==> swift run RegressionTests (fresh clone)"
(cd "$tmp/clone" && swift run RegressionTests)

echo "==> Fresh-clone gate PASSED"
