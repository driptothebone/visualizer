#!/bin/bash
# The shipping app icon must be byte-exactly the owner-approved Retro CRT
# blob-in-CRT artwork, and no SF-Symbol-derived app-icon path may exist.
#
# Usage:  bash scripts/verify_app_icon.sh
# Exit:   0 = approved artwork present and pinned; 1 = any drift.
#
# The pinned table is the same table recorded in assets/app-icon/PROVENANCE.md
# and asserted by the Plan 13 regression suite. An icon change is a new
# byte-bearing candidate: update the artwork, this table and the provenance
# record together.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
iconset="$repo_root/visualizer/visualizer/Assets.xcassets/AppIcon.appiconset"
provenance="$repo_root/assets/app-icon/PROVENANCE.md"
fail=0

expected="icon_16x16.png                 d6ae9c29b36b759f3df6c8b6cd8ebbb7d4f7bf5abf0e2a1a2772b2ff71d56544
icon_16x16@2x.png              ffefa6042ef58f80c31e7300099780f4c8896dee232d4cca30e08f8a1759e65b
icon_32x32.png                 ffefa6042ef58f80c31e7300099780f4c8896dee232d4cca30e08f8a1759e65b
icon_32x32@2x.png              44aa8d0551ed683a484bf33b92c78e7f4a54603e7bb3527aba0ccd958214e3ab
icon_128x128.png               35f332a91d9f3eee1fae095a4a0b60c0c718d222efaff44e9bfefa851d6a6a5b
icon_128x128@2x.png            45132d4dcc9b7b2c365c81398eb9394203f650ec50d98bbb94485a60d4aa88eb
icon_256x256.png               45132d4dcc9b7b2c365c81398eb9394203f650ec50d98bbb94485a60d4aa88eb
icon_256x256@2x.png            0b1017107ad0853d052fb1e15f9fb34814624b9a1f67857c8d38c2d2bb4e203e
icon_512x512.png               0b1017107ad0853d052fb1e15f9fb34814624b9a1f67857c8d38c2d2bb4e203e
icon_512x512@2x.png            79d21b1b9cc3199019c0904bacef55307b326061e4b795f23174036ce4eda13d"

if [ ! -d "$iconset" ]; then
  printf 'FAIL: app icon set missing: %s\n' "$iconset" >&2
  exit 1
fi

while read -r file digest; do
  [ -n "$file" ] || continue
  if [ ! -f "$iconset/$file" ]; then
    printf 'FAIL: approved icon file missing: %s\n' "$file" >&2
    fail=1
    continue
  fi
  actual="$(shasum -a 256 "$iconset/$file" | awk '{print $1}')"
  if [ "$actual" != "$digest" ]; then
    printf 'FAIL: %s is not the approved artwork\n  expected %s\n  actual   %s\n' "$file" "$digest" "$actual" >&2
    fail=1
  fi
done <<< "$expected"

# Exactly these PNGs: an extra or renamed icon is unapproved artwork.
while read -r found; do
  [ -n "$found" ] || continue
  base="$(basename "$found")"
  if ! grep -q "^$base " <<< "$expected"; then
    printf 'FAIL: unapproved icon file in the app icon set: %s\n' "$base" >&2
    fail=1
  fi
done < <(find "$iconset" -maxdepth 1 -name '*.png' | sort)

# The provenance record must exist and pin the shipping master.
if [ ! -f "$provenance" ]; then
  printf 'FAIL: icon provenance record missing: %s\n' "$provenance" >&2
  fail=1
elif ! grep -q "79d21b1b9cc3199019c0904bacef55307b326061e4b795f23174036ce4eda13d" "$provenance"; then
  printf 'FAIL: provenance record does not pin the approved 1024 px master\n' >&2
  fail=1
fi

# No SF-Symbol-derived app-icon generator may live in the tree.
for stale in "$repo_root/scripts/generate_appicon.swift"; do
  if [ -e "$stale" ]; then
    printf 'FAIL: SF-Symbol-derived icon generator still present: %s\n' "$stale" >&2
    fail=1
  fi
done
if grep -rIl --exclude-dir=.git --exclude-dir=worktrees --exclude-dir=.build \
     --exclude='verify_app_icon.sh' --exclude='PROVENANCE.md' --exclude='THIRD-PARTY-NOTICES.md' \
     'NSImage(systemSymbolName' "$repo_root/scripts" >/dev/null 2>&1; then
  printf 'FAIL: a script still renders the app icon from an SF Symbol\n' >&2
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  printf 'App icon gate FAILED\n' >&2
  exit 1
fi
printf 'App icon gate PASSED — %s\n' "$iconset"
