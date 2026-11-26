#!/bin/bash
# Build and install the non-expiring visualizer menu-bar app from the Xcode
# project. The widget target remains in the project for later, but the installed
# bundle deliberately excludes it and uses free ad-hoc signing: no Apple
# Developer membership, Personal Team, provisioning profile, or weekly rebuild.
#
# As of session 81 the app is an Xcode project (visualizer/visualizer.xcodeproj)
# with two targets: the `visualizer` menu-bar app and the parked
# `visualizerWidgetExtension` desktop widget. Building the app scheme still
# compile-checks both targets, then this script strips the extension and any
# provisioning metadata before ad-hoc signing the menu-bar bundle.
#
# To restore the widget later, build the unified scheme with an appropriate
# Apple team/profile and do not run the strip/ad-hoc packaging below. The widget
# requires the App Group entitlement; the default menu-bar build does not.
#
# The legacy SwiftPM hand-bundled app (/Applications/my apps/Visualizer for
# Claude.app) is retired (session 82). The current Xcode bundle uses the same
# parent directory as /Applications/my apps/visualizer.app. `swift build` still
# builds the shared Core + the ClaudeVisualizer executable as a fast headless
# compile check, but it is NOT the shipping build — this script (Xcode) is.
set -e

# ---------------------------------------------------------------------------
# Plan 13 — owner-gated transition.
#
# This legacy all-in-one path builds, replaces the installed bundle with NO
# rollback copy, provisions the Claude statusLine hook and relaunches the app.
# It is kept only as an explicit escape hatch. The reviewed release path is:
#
#   scripts/build-release.sh   (build + ad-hoc sign, outside the repo)
#   scripts/verify-release.sh  (identity/entitlement/icon/license/DMG gates)
#   scripts/install-release.sh (owner-approved replace WITH a hashed rollback)
#
# Nothing below runs unless the operator sets VISUALIZER_LEGACY_INSTALL=1 for a
# named, reviewed reason.
if [ "${VISUALIZER_LEGACY_INSTALL:-}" != "1" ]; then
  cat >&2 <<'MSG'
REFUSED: install.sh is a legacy escape hatch, not the Phase 1 release path.

It replaces /Applications/my apps/visualizer.app with no rollback copy.

Use the reviewed path instead:
  bash scripts/build-release.sh --output <dir outside the repo>
  bash scripts/verify-release.sh <dir>/<candidate>/visualizer.app
  VISUALIZER_INSTALL_APPROVED=1 bash scripts/install-release.sh \
      --candidate <dir>/<candidate>/visualizer.app --approval <owner receipt>

If you truly need the legacy path (named reason, owner aware), re-run with:
  VISUALIZER_LEGACY_INSTALL=1 bash install.sh
MSG
  exit 78
fi

python3 "$(dirname "$0")/scripts/bounded_build.py" guard --repo "$(dirname "$0")"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$SCRIPT_DIR/visualizer/visualizer.xcodeproj"
SCHEME="visualizer"
DERIVED="/tmp/visualizer-build"
APP_PATH="/Applications/my apps/visualizer.app"
BUILT="$DERIVED/Build/Products/Release/visualizer.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister"
STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/visualizer-install.XXXXXX")"
STAGED_APP="$STAGE_ROOT/visualizer.app"
trap 'rm -rf "$STAGE_ROOT"' EXIT

echo "==> Building app sources (Xcode Release, no Apple signing)"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" \
  -destination 'generic/platform=macOS' \
  -configuration Release -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build

[ -d "$BUILT" ] || { echo "!! Build product missing: $BUILT" >&2; exit 1; }

echo "==> Preparing widget-less ad-hoc bundle"
ditto "$BUILT" "$STAGED_APP"
swift build --configuration release --product visualizer-api
CLI_BIN="$(swift build --configuration release --product visualizer-api --show-bin-path)/visualizer-api"
test -x "$CLI_BIN"
mkdir -p "$STAGED_APP/Contents/Resources"
ditto "$CLI_BIN" "$STAGED_APP/Contents/Resources/visualizer-api"
rm -rf "$STAGED_APP/Contents/PlugIns" "$STAGED_APP/Contents/_CodeSignature"
rm -f "$STAGED_APP/Contents/embedded.provisionprofile"
plutil -replace LSMinimumSystemVersion -string 14.0 "$STAGED_APP/Contents/Info.plist" 2>/dev/null || true
xattr -cr "$STAGED_APP"
xcrun strip -S "$STAGED_APP/Contents/MacOS/visualizer"
codesign --force --sign - "$STAGED_APP/Contents/Resources/visualizer-api"
codesign --force --deep --sign - "$STAGED_APP"
codesign --verify --deep --strict --verbose=2 "$STAGED_APP"
[ ! -e "$STAGED_APP/Contents/PlugIns" ] || { echo "!! Widget extension was not removed" >&2; exit 1; }
[ ! -e "$STAGED_APP/Contents/embedded.provisionprofile" ] || { echo "!! Provisioning profile was not removed" >&2; exit 1; }

echo "==> Installing to $APP_PATH"
osascript -e 'quit app "visualizer"' 2>/dev/null || true
sleep 1
pkill -x visualizer 2>/dev/null || true
pkill -x visualizerWidgetExtension 2>/dev/null || true
# A case-only product rename can leave the old extension process resident until
# logout; stop it explicitly while migrating an existing installation.
pkill -x VisualizerWidgetExtension 2>/dev/null || true
sleep 1
mkdir -p "$(dirname "$APP_PATH")"
# Remove the pre-rename extension registration before replacing the
# case-equivalent bundle path on the default case-insensitive filesystem.
pluginkit -r "/Applications/my apps/Visualizer.app/Contents/PlugIns/VisualizerWidgetExtension.appex" \
  2>/dev/null || true
rm -rf "$APP_PATH"
ditto "$STAGED_APP" "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

echo "==> Re-registering with LaunchServices"
"$LSREGISTER" -f "$APP_PATH"

# ---------------------------------------------------------------------------
# Provision the rate-limit capture hook (belt-and-suspenders).
#
# Claude's session/general-weekly rows can use Claude Code's statusLine output.
# Fable 5 comes from the app's separate bounded read-only OAuth usage probe.
# Claude Code pipes its statusLine JSON (which carries a
# `rate_limits` object) to capture-rates.sh, which writes it to
# ~/Library/Application Support/visualizer/rate-limits-<session>.json. Without this wiring the bars
# remain unavailable even while sessions track fine.
#
# The app ALSO self-provisions this on first launch (HookProvisioner), so this
# block is redundant when the app has already run — but it makes the hook ready
# before first launch and never clobbers a user's existing custom statusLine.
# ---------------------------------------------------------------------------
VIS_DIR="$HOME/Library/Application Support/visualizer"
SETTINGS="$HOME/.claude/settings.json"
HOOK_CMD='bash "$HOME/Library/Application Support/visualizer/capture-rates.sh"'

mkdir -p "$VIS_DIR"
chmod 700 "$VIS_DIR"
cp "$SCRIPT_DIR/scripts/capture-rates.sh" "$VIS_DIR/capture-rates.sh"
chmod 755 "$VIS_DIR/capture-rates.sh"
echo "==> Installed rate-limit capture hook: $VIS_DIR/capture-rates.sh"

# Non-clobbering merge of the statusLine entry into ~/.claude/settings.json.
# The helper writes a same-directory temporary file, flushes it, preserves the
# existing mode, and atomically replaces settings only after a complete write.
/usr/bin/python3 "$SCRIPT_DIR/scripts/merge-status-line.py" "$SETTINGS" "$HOOK_CMD"

# ---------------------------------------------------------------------------
# F-091 drift guard: the :8077 dashboard service does NOT run dashboard/ from
# the repo — Services Hub launches a COPY at ~/Tools/visualizer-dashboard.
# Drift is silent by construction (the stale copy starts fine, health-checks
# green, and serves a valid /api/state while missing landed fixes), so every
# install compares the deployed copy against the repo and shouts on mismatch.
# Non-fatal: a Mac without the deployed service just skips this.
# ---------------------------------------------------------------------------
DEPLOYED_DASH="$HOME/Tools/visualizer-dashboard"
if [ -d "$DEPLOYED_DASH" ]; then
  DASH_DRIFT=""
  for f in server.py index.html; do
    if [ -f "$DEPLOYED_DASH/$f" ] && ! cmp -s "$SCRIPT_DIR/dashboard/$f" "$DEPLOYED_DASH/$f"; then
      DASH_DRIFT="$DASH_DRIFT $f"
    fi
  done
  # Blob World embed assets (Route A): the dashboard serves the same web app
  # the visualizer bundles under /blobworld, so the deployed copy needs a
  # matching BlobWorldWeb folder. Without it the route 404s silently.
  BLOB_SRC="$SCRIPT_DIR/visualizer/visualizer/BlobWorldWeb"
  if [ -d "$BLOB_SRC" ]; then
    if [ ! -f "$DEPLOYED_DASH/BlobWorldWeb/index.html" ] \
      || ! cmp -s "$BLOB_SRC/index.html" "$DEPLOYED_DASH/BlobWorldWeb/index.html"; then
      DASH_DRIFT="$DASH_DRIFT BlobWorldWeb"
    fi
  fi
  if [ -n "$DASH_DRIFT" ]; then
    echo ""
    echo "!! =================================================================="
    echo "!! DASHBOARD DRIFT:$DASH_DRIFT in $DEPLOYED_DASH"
    echo "!! differ(s) from the repo dashboard. The :8077 service is"
    echo "!! running STALE code. Re-sync and restart the Services Hub service:"
    echo "!!   cp '$SCRIPT_DIR/dashboard/server.py' '$SCRIPT_DIR/dashboard/index.html' '$DEPLOYED_DASH/'"
    if [ -d "$BLOB_SRC" ]; then
      echo "!!   rm -rf '$DEPLOYED_DASH/BlobWorldWeb' && cp -R '$BLOB_SRC' '$DEPLOYED_DASH/BlobWorldWeb'"
    fi
    echo "!! =================================================================="
    echo ""
  fi
fi

echo "==> Relaunching"
open "$APP_PATH"

echo ""
echo "Installed: $APP_PATH (menu-bar app, ad-hoc signed, no expiring profile)"
echo "Widget target preserved in Xcode but parked from the default build."
echo "Launch at login: System Settings -> General -> Login Items -> add 'visualizer'."
