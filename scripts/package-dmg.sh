#!/bin/bash
# DMG packaging — one restrained universal DMG that follows
# the shared macOS DMG convention: the exact verified .app, an `Applications`
# relative symlink, the project LICENSE, the third-party notices plus their
# license texts, and INSTALL.txt reporting signing and app-ticket proof honestly.
# The DMG container itself is not signed, submitted or stapled here.
#
# Nothing else goes in: no source checkout, no private state, no credentials, no
# model cache, no logs, no screenshots, no updater, no installer package, no
# network bootstrap service.
#
# Usage:
#   bash scripts/package-dmg.sh /path/to/visualizer.app [output-dir]
#
# Refuses to overwrite an existing DMG. Never installs or publishes anything.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/release-identity.sh"

APP="${1:-}"
OUT_DIR="${2:-}"
[ -n "$APP" ] || { printf 'usage: package-dmg.sh <app> [output-dir]\n' >&2; exit 64; }
[ -d "$APP" ] || { printf 'FAIL: app not found: %s\n' "$APP" >&2; exit 1; }

EXE="$APP/Contents/MacOS/$VISUALIZER_EXECUTABLE_NAME"
[ -x "$EXE" ] || { printf 'FAIL: %s is not an executable app bundle\n' "$APP" >&2; exit 1; }

# Only the exact verified candidate may be packaged.
ENTITY_ARCHS="$(lipo -archs "$EXE" 2>/dev/null | tr -s ' ' | sed 's/^ //;s/ $//')"
SORTED_ENTITY_ARCHS="$(tr ' ' '\n' <<< "$ENTITY_ARCHS" | sort | tr '\n' ' ' | sed 's/ *$//')"
SORTED_REQUIRED_ARCHS="$(tr ' ' '\n' <<< "$VISUALIZER_REQUIRED_ARCHS" | sort | tr '\n' ' ' | sed 's/ *$//')"
[ "$SORTED_ENTITY_ARCHS" = "$SORTED_REQUIRED_ARCHS" ] \
  || { printf 'FAIL: app architectures "%s" != "%s" — run scripts/verify-release.sh first\n' "$ENTITY_ARCHS" "$VISUALIZER_REQUIRED_ARCHS" >&2; exit 1; }
codesign --verify --deep --strict "$APP" >/dev/null 2>&1 \
  || { printf 'FAIL: app does not pass codesign verification\n' >&2; exit 1; }
[ ! -e "$APP/Contents/PlugIns" ] || { printf 'FAIL: app embeds PlugIns\n' >&2; exit 1; }

[ -n "$OUT_DIR" ] || OUT_DIR="$(dirname "$APP")"

# Release bytes may not be written inside the tracked repository: the DMG is an
# output artifact, so it lives beside the candidate, outside the worktree.
case "$OUT_DIR" in
  "$REPO_ROOT"|"$REPO_ROOT"/*)
    printf 'REFUSED: release bytes may not be written inside the tracked repository: %s\n' "$OUT_DIR" >&2
    printf 'Pass an output directory outside %s (for example the evidence root).\n' "$REPO_ROOT" >&2
    exit 64 ;;
esac

DMG="$OUT_DIR/$VISUALIZER_DMG_NAME"
if [ -e "$DMG" ]; then
  printf 'FAIL: refusing to overwrite existing DMG: %s\n' "$DMG" >&2
  exit 1
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/visualizer-dmg-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
ROOT="$STAGE/Visualizer"
mkdir -p "$ROOT"

echo "==> Staging DMG contents"
ditto "$APP" "$ROOT/visualizer.app"
ln -s /Applications "$ROOT/Applications"
cp "$REPO_ROOT/LICENSE" "$ROOT/LICENSE"
cp "$REPO_ROOT/THIRD-PARTY-NOTICES.md" "$ROOT/THIRD-PARTY-NOTICES.md"
cp "$REPO_ROOT/visualizer/visualizer/BlobWorldWeb/vendor/phaser-LICENSE.md" "$ROOT/phaser-LICENSE.md"
cp "$REPO_ROOT/visualizer/visualizer/BlobWorldWeb/vendor/PressStart2P-OFL.txt" "$ROOT/PressStart2P-OFL.txt"

# INSTALL.txt states the signature the packaged app really carries.
APP_SIGNER="$(visualizer_signer_of "$ROOT/visualizer.app")"
OPENING_SENTENCE="It is not a Developer ID build and
Apple has not verified it. macOS Gatekeeper will therefore refuse a normal
double-click the first time."
FIRST_OPEN_STEP='Open it once with right-click -> Open -> Open, or approve it in
     System Settings -> Privacy & Security -> "Open Anyway".'
if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
  python3 "$VISUALIZER_APPLE_HELPER" verify "$ROOT/visualizer.app"
  FIRST_OPEN_STEP='Open the app normally. If macOS rejects it, stop and verify the
     exact download and notarization evidence; do not disable Gatekeeper.'
elif [[ "$APP_SIGNER" == 'Developer ID Application: '* ]]; then
  printf 'FAIL: Developer ID packaging requires explicit developer-id mode, identity and team\n' >&2
  exit 1
fi
case "$APP_SIGNER" in
  'Developer ID Application: '*)
    # Publish only the team from the verified leaf identity, not its holder.
    TEAM_SUFFIX=' \(([A-Z0-9]{10})\)$'
    if [[ ! "$APP_SIGNER" =~ $TEAM_SUFFIX ]] || [ "${BASH_REMATCH[1]}" != "$VISUALIZER_TEAM_ID" ]; then
      printf 'FAIL: cannot extract the verified Developer ID team from the app signer\n' >&2
      exit 1
    fi
    SIGNING_SENTENCE="This app is signed with an Apple Developer ID (team ${BASH_REMATCH[1]})."
    OPENING_SENTENCE="Notarization has NOT been established. A Developer ID signature alone is not Apple notarization."
    if xcrun stapler validate "$ROOT/visualizer.app" >/dev/null 2>&1; then
      OPENING_SENTENCE="An Apple notarization ticket was validated for this app. This does not notarize the DMG container."
    fi ;;
  adhoc) SIGNING_SENTENCE="This app is AD-HOC SIGNED and NOT NOTARIZED." ;;
  "$VISUALIZER_PUBLISHER_SIGN_IDENTITY")
    SIGNING_SENTENCE="This app is SIGNED BY ITS PUBLISHER with a self-signed certificate, and is NOT NOTARIZED." ;;
  *) SIGNING_SENTENCE="This app is signed with a self-signed certificate and is NOT NOTARIZED." ;;
esac

cat > "$ROOT/INSTALL.txt" <<EOF
$VISUALIZER_PRODUCT_NAME $VISUALIZER_VERSION_LABEL — macOS $VISUALIZER_MIN_MACOS or later ($VISUALIZER_REQUIRED_ARCHS)

$SIGNING_SENTENCE $OPENING_SENTENCE

Install
  1. Drag visualizer.app onto the Applications shortcut in this window.
  2. $FIRST_OPEN_STEP
  3. It appears in the menu bar; it has no Dock icon.

Uninstall
  Quit it from the menu bar, then move /Applications/visualizer.app to the Trash.
  Local data stays under your home directory; see PRIVACY.md in the source
  repository for the exact paths and how to delete it.

Verify the download (optional)
  shasum -a 256 $VISUALIZER_DMG_NAME

Requirements
  macOS $VISUALIZER_MIN_MACOS+. Claude Code, Codex CLI and/or Hermes must already
  exist locally for their provider rows to populate. No account, subscription or
  cloud service is required by this app.

Licensing
  Project MIT license: LICENSE (Copyright (c) 2026 driptothebone).
  Third-party notices: THIRD-PARTY-NOTICES.md, phaser-LICENSE.md,
  PressStart2P-OFL.txt.
EOF

echo "==> Creating DMG: $DMG"
mkdir -p "$OUT_DIR"
hdiutil create -quiet -volname "$VISUALIZER_PRODUCT_NAME" -fs HFS+ \
  -srcfolder "$ROOT" -format UDZO -imagekey zlib-level=9 "$DMG"

echo "==> Verifying DMG"
hdiutil verify "$DMG" >/dev/null
MOUNT="$(mktemp -d "${TMPDIR:-/tmp}/visualizer-dmg-verify.XXXXXX")"
hdiutil attach "$DMG" -mountpoint "$MOUNT" -nobrowse -readonly >/dev/null
[ -d "$MOUNT/visualizer.app" ] || { printf 'FAIL: mounted DMG lacks the app\n' >&2; exit 1; }
[ -L "$MOUNT/Applications" ] || { printf 'FAIL: mounted DMG lacks the Applications symlink\n' >&2; exit 1; }
codesign --verify --deep --strict "$MOUNT/visualizer.app" >/dev/null
if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
  python3 "$VISUALIZER_APPLE_HELPER" verify "$MOUNT/visualizer.app"
fi
hdiutil detach "$MOUNT" >/dev/null
rmdir "$MOUNT" 2>/dev/null || true

echo ""
echo "Packaged (NOT published): $DMG"
printf 'DMG SHA-256: %s\n' "$(shasum -a 256 "$DMG" | awk '{print $1}')"
printf 'DMG bytes:   %s\n' "$(stat -f%z "$DMG")"
echo "Run scripts/verify-release.sh <app> $DMG for the full member/signature audit."
