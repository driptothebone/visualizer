#!/bin/bash
# Build/install the widget-less ad-hoc visualizer menu-bar app and drop the same
# non-expiring bundle in iCloud Drive for moving to another Mac.
#
# The handoff deliverable is:
#   ~/Library/Mobile Documents/com~apple~CloudDocs/Apps/visualizer.zip
#
# On the other Mac, use visualizer.zip first: expand it, create /Applications/my
# apps if needed, drag visualizer.app there, then launch it. First launch on a
# Mac that didn't build it:
# right-click -> Open -> Open once, or approve it in System Settings ->
# Privacy & Security -> Open Anyway.
#
# The widget source/target remains in Xcode but is intentionally parked. Both the
# local install and this zip exclude it, contain no provisioning profile, and use
# free ad-hoc signing. A paid Developer ID build can be added later without
# changing the menu-bar app's source architecture.
#
# Do not leave a raw .app bundle in iCloud Drive: FileProvider/Finder can attach
# FinderInfo xattrs to bundle directories after copy, which invalidates strict
# code-signing verification. The zip is created from a clean non-iCloud staging
# directory and verifies after extraction.
#
# Developer ID + notarization would remove the one-time Gatekeeper step, but is
# not required to run or maintain this private build.
set -e

# ---------------------------------------------------------------------------
# Plan 13 — owner-gated iCloud export.
#
# This legacy path installs the app via install.sh and then REPLACES the
# protected iCloud handoff (deleting the raw bundle, the legacy "Visualizer
# Builds" folder and older zips). The documented Phase 1 order is the build Mac
# first, iCloud only after the owner approves the exact accepted candidate, so this
# script must never run by accident. It also bypasses the managed bounded-build
# ownership that every other build path uses.
#
# Nothing below runs unless the operator sets VISUALIZER_ICLOUD_EXPORT=1 and
# has already installed the exact accepted candidate.
if [ "${VISUALIZER_ICLOUD_EXPORT:-}" != "1" ]; then
  cat >&2 <<'MSG'
REFUSED: build_app.sh replaces the protected iCloud handoff and installs first.

Reviewed Phase 1 order:
  1. bash scripts/build-release.sh --output <dir outside the repo>
  2. bash scripts/verify-release.sh <dir>/<candidate>/visualizer.app [<dmg>]
  3. owner reviews the receipt, then approves installation
  4. VISUALIZER_INSTALL_APPROVED=1 bash scripts/install-release.sh --candidate ... --approval ...
  5. only after the owner accepts the installed candidate, promote to iCloud

If the iCloud promotion is separately approved for this exact candidate, re-run:
  VISUALIZER_ICLOUD_EXPORT=1 bash scripts/build_app.sh
MSG
  exit 78
fi

python3 "$(dirname "$0")/bounded_build.py" guard --repo "$(dirname "$0")"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="visualizer"
SRC="/Applications/my apps/$APP_NAME.app"
DEST_DIR="${VISUALIZER_HANDOFF_DIR:-$HOME/Library/Mobile Documents/com~apple~CloudDocs/Apps}"
DEST="$DEST_DIR/$APP_NAME.app"
DEST_ZIP="$DEST_DIR/$APP_NAME.zip"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/visualizer-handoff.XXXXXX")"
TMP_APP="$TMP_ROOT/$APP_NAME.app"
trap 'rm -rf "$TMP_ROOT"' EXIT

clean_finder_metadata() {
  local target="$1"
  local finder_info_count

  for _ in 1 2 3 4 5; do
    chflags -R nohidden "$target" 2>/dev/null || true
    /usr/bin/SetFile -a v "$target" 2>/dev/null || true
    xattr -dr com.apple.FinderInfo "$target" 2>/dev/null || true
    xattr -cr "$target" 2>/dev/null || true
    chflags -R nohidden "$target" 2>/dev/null || true
    finder_info_count="$(find "$target" -xattrname com.apple.FinderInfo -print 2>/dev/null | wc -l | tr -d ' ')"
    [ "$finder_info_count" = "0" ] && break
    sleep 0.5
  done
}

echo "==> Building + installing via install.sh (Xcode)"
bash "$REPO_DIR/install.sh"

echo "==> Preparing portable menu-bar app"
[ -d "$SRC" ] || { echo "!! Installed app missing: $SRC" >&2; exit 1; }
mkdir -p "$DEST_DIR"
rm -rf "$TMP_APP"
ditto "$SRC" "$TMP_APP"
rm -rf "$TMP_APP/Contents/PlugIns"
rm -f "$TMP_APP/Contents/embedded.provisionprofile"
plutil -replace LSMinimumSystemVersion -string 14.0 "$TMP_APP/Contents/Info.plist" 2>/dev/null || true
clean_finder_metadata "$TMP_APP"
codesign --force --deep --sign - "$TMP_APP"
clean_finder_metadata "$TMP_APP"
codesign --verify --deep --strict --verbose=2 "$TMP_APP"

echo "==> Creating portable zip"
rm -f "$DEST_ZIP"
ditto -c -k --keepParent --norsrc --noextattr "$TMP_APP" "$DEST_ZIP"
mkdir -p "$TMP_ROOT/verify"
ditto -x -k "$DEST_ZIP" "$TMP_ROOT/verify"
codesign --verify --deep --strict --verbose=2 "$TMP_ROOT/verify/$APP_NAME.app"

echo "==> Removing stale raw iCloud app bundle"
rm -rf "$DEST"

echo "==> Staging legacy peer dashboard-service files (scripts/setup-peer-dashboard.sh)"
DASH_STAGE="$DEST_DIR/visualizerDashboard"
rm -rf "$DASH_STAGE"
mkdir -p "$DASH_STAGE"
cp -R "$REPO_DIR/dashboard/pwa" "$DASH_STAGE/pwa"
cp "$REPO_DIR/dashboard/server.py" "$REPO_DIR/dashboard/index.html" \
   "$REPO_DIR/scripts/setup-peer-dashboard.sh" "$DASH_STAGE/"
# Blob World embed assets (Route A): the dashboard serves the same web app the
# app bundles, so carry them in the staged dashboard service and the peer Mac's
# deployed copy can serve /blobworld from :8077.
if [ -d "$REPO_DIR/visualizer/visualizer/BlobWorldWeb" ]; then
  cp -R "$REPO_DIR/visualizer/visualizer/BlobWorldWeb" "$DASH_STAGE/BlobWorldWeb"
fi

echo ""
echo "Ready:"
echo "    zip: $DEST_ZIP"
du -sh "$DEST_ZIP" | awk '{print "    size:", $1}'
echo "    peer service staging: $DASH_STAGE"
