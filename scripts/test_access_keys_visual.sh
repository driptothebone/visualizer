#!/bin/sh
# Agent-cli lane: before/after renders of the access-key settings.
#
# Compiles Tests/AccessKeysVisualHarness with swiftc against the already-built
# ClaudeVisualizerCore archive and the exact production view files it shows,
# then renders each surface offscreen at 2x in the Standard and Retro themes.
# Headless rendering only: no app launch, no live listener, no live key list,
# no Keychain and no live preferences. The fixture keys live in a private temp
# folder the harness removes; the secret it shows is a fake fixture value.
#
# Run: scripts/test_access_keys_visual.sh <output folder>
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$ROOT"
OUTPUT=${1:?Pass the screenshot output folder}
BUILD_DIR=$(swift build --show-bin-path)
if [ ! -f "$BUILD_DIR/libClaudeVisualizerCore.a" ] || [ ! -f "$BUILD_DIR/libTicToolsTheme.a" ]; then
    printf '%s\n' 'access keys visual pass: building ClaudeVisualizerCore and TicToolsTheme first (swift build)'
    swift build --product ClaudeVisualizerCore >/dev/null
    swift build --product TicToolsTheme >/dev/null
fi
WORK=$(mktemp -d "${TMPDIR:-/tmp}/visualizer-agentcli-visualbuild.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM
VIEWS=visualizer/visualizer/ClaudeVisualizer/Views
swiftc -Xfrontend -disable-sandbox -module-cache-path "$WORK/module-cache" -parse-as-library \
  -I "$BUILD_DIR" -L "$BUILD_DIR" -lClaudeVisualizerCore -lTicToolsTheme -lsqlite3 \
  Tests/AccessKeysVisualHarness/main.swift \
  Tests/AccessKeysVisualHarness/BeforeAccessTokenViews.swift \
  "$VIEWS/VisualizerTheme.swift" \
  "$VIEWS/SettingsStyle.swift" \
  "$VIEWS/AccessKeysSettingsView.swift" \
  "$VIEWS/ConnectionKeyRows.swift" \
  -o "$WORK/render-access-keys"
"$WORK/render-access-keys" "$OUTPUT" "$ROOT"
