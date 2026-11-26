#!/bin/bash
# Phase 1 release build — produces ONE signed, widget-less, unnotarized
# universal Visualizer.app in an output directory OUTSIDE this repository.
# Signing is ad-hoc by default; the public release sets VISUALIZER_SIGN_IDENTITY
# (and optionally VISUALIZER_SIGN_KEYCHAIN) to the self-signed local publisher
# identity — see scripts/release-identity.sh. Developer ID
# requires explicit mode, identity and team; it never submits for notarization.
#
# It deliberately does NOT install, relaunch, register, export to iCloud,
# publish, or delete anything. Installation is a separate, owner-approved action
# (scripts/install-release.sh); this script only builds bytes.
#
# Usage:
#   bash scripts/build-release.sh --output /path/outside/repo [--candidate-id ID]
#
# Output layout (all outside the tracked tree):
#   <output>/<candidate-id>/visualizer.app
#   <output>/<candidate-id>/build-identity.txt
#   <output>/.deriveddata/            (Xcode derived data for this build only)
#
# Fail-closed rules:
#   * output must be outside the repository;
#   * the candidate directory must not already exist (no overwrite, ever);
#   * a build product containing PlugIns/ or embedded.provisionprofile is a hard
#     failure, not something to strip silently — the app target must not embed
#     the parked widget at all;
#   * the app must carry LICENSE and THIRD-PARTY-NOTICES.md in its Resources.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/release-identity.sh"

OUTPUT=""
CANDIDATE_ID=""

while [ $# -gt 0 ]; do
  case "$1" in
    --output) OUTPUT="${2:-}"; shift 2 ;;
    --candidate-id) CANDIDATE_ID="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) printf 'unknown argument: %s\n' "$1" >&2; exit 64 ;;
  esac
done

if [ -z "$OUTPUT" ]; then
  printf 'FAIL: --output is required and must point outside the repository\n' >&2
  exit 64
fi
if [ -n "$(git -C "$REPO_ROOT" status --porcelain --untracked-files=all)" ]; then
  printf 'REFUSED: release source must be a clean committed tree\n' >&2
  exit 1
fi
case "$OUTPUT" in
  "$REPO_ROOT"|"$REPO_ROOT"/*)
    printf 'REFUSED: release bytes may not be built inside the tracked repository: %s\n' "$OUTPUT" >&2
    exit 64 ;;
esac

if [ -z "$CANDIDATE_ID" ]; then
  CANDIDATE_ID="visualizer-${VISUALIZER_MARKETING_VERSION}-${VISUALIZER_BUILD_VERSION}-$(date -u +%Y%m%dT%H%M%SZ)-$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
fi

CANDIDATE_DIR="$OUTPUT/$CANDIDATE_ID"
if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
  # Resolve aliases and refuse existing/installed outputs before any writer.
  case "$CANDIDATE_ID" in ''|.|..|*/*) printf 'FAIL: candidate id must be one path component\n' >&2; exit 64 ;; esac
  CANDIDATE_DIR="$(python3 "$VISUALIZER_APPLE_HELPER" new-output "$CANDIDATE_DIR")"
fi
if [ -e "$CANDIDATE_DIR" ]; then
  printf 'FAIL: candidate directory already exists; refusing to overwrite: %s\n' "$CANDIDATE_DIR" >&2
  exit 1
fi

# Shared-storage contract: bulk build work runs behind the owner-approved
# storage guard when it is installed on this machine. The path is never baked
# into this file — point VISUALIZER_STORAGE_GUARD at the guard, or set
# VISUALIZER_SKIP_STORAGE_GUARD=1 for a named, reviewed reason.
GUARD="${VISUALIZER_STORAGE_GUARD:-${HOME:-/tmp}/.hermes/scripts/storage_guard.py}"
if [ -f "$GUARD" ]; then
  python3 "$GUARD" --check
elif [ "${VISUALIZER_SKIP_STORAGE_GUARD:-}" = "1" ]; then
  printf 'NOTE: storage guard skipped by explicit VISUALIZER_SKIP_STORAGE_GUARD=1\n' >&2
else
  printf 'REFUSED: the owner-approved storage guard was not found at %s\n' "$GUARD" >&2
  printf 'Set VISUALIZER_STORAGE_GUARD to its real path, or VISUALIZER_SKIP_STORAGE_GUARD=1 for a named review.\n' >&2
  exit 1
fi

# Fail before the long build when a named signing identity is not usable.
SIGN_ARGS=()
while IFS= read -r arg; do SIGN_ARGS+=("$arg"); done < <(visualizer_codesign_sign_args)
if [ "$VISUALIZER_SIGN_IDENTITY" != "-" ]; then
  if [ -n "$VISUALIZER_SIGN_KEYCHAIN" ] && [ ! -f "$VISUALIZER_SIGN_KEYCHAIN" ]; then
    printf 'FAIL: VISUALIZER_SIGN_KEYCHAIN does not exist: %s\n' "$VISUALIZER_SIGN_KEYCHAIN" >&2
    exit 1
  fi
  # A self-signed certificate is never "valid" (trusted) to find-identity, so
  # list every code-signing identity and match the exact quoted name.
  VALID_ONLY=()
  [ "$VISUALIZER_DISTRIBUTION_MODE" != "developer-id" ] || VALID_ONLY=(-v)
  # macOS Bash 3 treats an empty array as unset under nounset; expand only
  # when populated, preserving the Developer ID -v filter and exact arguments.
  IDENTITIES="$(security find-identity ${VALID_ONLY[@]+"${VALID_ONLY[@]}"} -p codesigning ${VISUALIZER_SIGN_KEYCHAIN:+"$VISUALIZER_SIGN_KEYCHAIN"} 2>/dev/null)" || exit 1
  if ! grep -F "\"$VISUALIZER_SIGN_IDENTITY\"" <<< "$IDENTITIES" >/dev/null; then
    printf 'FAIL: signing identity "%s" was not found%s\n' "$VISUALIZER_SIGN_IDENTITY" \
      "${VISUALIZER_SIGN_KEYCHAIN:+ in $VISUALIZER_SIGN_KEYCHAIN}" >&2
    printf 'No signing fallback is performed.\n' >&2
    exit 1
  fi
fi
echo "==> signing as: $VISUALIZER_SIGNING_LABEL"

DERIVED="$OUTPUT/.deriveddata"
if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
  # Never reuse/re-sign a current candidate or touch shared managed caches.
  mkdir -p "$(dirname "$CANDIDATE_DIR")"
  mkdir "$CANDIDATE_DIR"
  DERIVED="$CANDIDATE_DIR/.deriveddata"
fi
PROJECT="$REPO_ROOT/visualizer/visualizer.xcodeproj"
BUILT="$DERIVED/Build/Products/Release/visualizer.app"

echo "==> Xcode Release build (no Apple signing), derived data: $DERIVED"
xcodebuild -project "$PROJECT" -scheme visualizer \
  -destination 'generic/platform=macOS' -configuration Release \
  -derivedDataPath "$DERIVED" \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build

if [ ! -d "$BUILT" ]; then
  printf 'FAIL: build product missing: %s\n' "$BUILT" >&2
  exit 1
fi

mkdir -p "$CANDIDATE_DIR"
APP="$CANDIDATE_DIR/visualizer.app"
ditto "$BUILT" "$APP"

# --- structural widget / provisioning exclusion -----------------------------
if [ -e "$APP/Contents/PlugIns" ]; then
  printf 'FAIL: app bundle embeds PlugIns — the parked widget must be excluded by the target, not stripped: %s\n' "$APP/Contents/PlugIns" >&2
  exit 1
fi
if [ -e "$APP/Contents/embedded.provisionprofile" ]; then
  printf 'FAIL: app bundle carries a provisioning profile\n' >&2
  exit 1
fi

# --- bundle-level release contents ------------------------------------------
for name in LICENSE THIRD-PARTY-NOTICES.md; do
  if [ ! -f "$APP/Contents/Resources/$name" ]; then
    printf 'FAIL: %s is not inside the app bundle Resources\n' "$name" >&2
    exit 1
  fi
done

# Build the promised HTTP-only CLI for the same architectures as the app.
CLI_BUILD="$OUTPUT/.cli-build"
[ "$VISUALIZER_DISTRIBUTION_MODE" != "developer-id" ] || CLI_BUILD="$CANDIDATE_DIR/.cli-build"
swift build --package-path "$REPO_ROOT" --scratch-path "$CLI_BUILD" \
  --configuration release --arch arm64 --arch x86_64 --product visualizer-api
CLI_BIN="$(swift build --package-path "$REPO_ROOT" --scratch-path "$CLI_BUILD" \
  --configuration release --arch arm64 --arch x86_64 --show-bin-path)/visualizer-api"
[ -x "$CLI_BIN" ] || { printf 'FAIL: visualizer-api was not built\n' >&2; exit 1; }
ditto "$CLI_BIN" "$APP/Contents/Resources/visualizer-api"
chmod 755 "$APP/Contents/Resources/visualizer-api"
xcrun strip -S "$APP/Contents/Resources/visualizer-api"

# --- signing, inside out ------------------------------------------------------
# Strip only the new candidate's debug symbols, which contain local build paths.
# Derived data and dSYMs retain symbolication information.
xcrun strip -S "$APP/Contents/MacOS/$VISUALIZER_EXECUTABLE_NAME"
xattr -cr "$APP" 2>/dev/null || true

# --- privacy gate on the fresh bytes, before any signature -------------------
# The same whole-bundle scan and reviewed allowlist that verify-release.sh runs
# at install time. A stale allowlist entry (one that no longer matches anything
# in this build) or an unreviewed hit stops the build here, before signing and
# notarization, instead of at install (issue #129). Signing only adds bytes, so
# nothing this scan passes can turn stale later.
PRIVACY_SCANNER="$SCRIPT_DIR/scan_release_privacy.py"
PRIVACY_ALLOWLIST="$SCRIPT_DIR/release-privacy-allowlist.json"
for required in "$PRIVACY_SCANNER" "$PRIVACY_ALLOWLIST"; do
  if [ ! -f "$required" ]; then
    printf 'FAIL: %s is missing — the release privacy gate cannot run; not signing\n' "$required" >&2
    exit 1
  fi
done
PRIVACY_REPORT="$CANDIDATE_DIR/build-privacy-scan.txt"
echo "==> privacy scan of the unsigned candidate bundle"
if ! PYTHONDONTWRITEBYTECODE=1 python3 "$PRIVACY_SCANNER" \
     --max-file-bytes 67108864 --fail-on-uninspectable \
     --allowlist "$PRIVACY_ALLOWLIST" "$APP" > "$PRIVACY_REPORT" 2>&1; then
  cat "$PRIVACY_REPORT" >&2
  printf 'FAIL: privacy scan of the unsigned candidate failed (stale allowlist entry or unreviewed hit) — not signing; see %s\n' "$PRIVACY_REPORT" >&2
  exit 1
fi

while read -r nested; do
  [ -n "$nested" ] || continue
  echo "==> signing nested code: $nested"
  codesign --force "${SIGN_ARGS[@]}" "$nested"
done < <(find "$APP/Contents" -type f \( -perm -u+x -o -name '*.dylib' -o -name '*.so' \) \
         ! -path "$APP/Contents/MacOS/$VISUALIZER_EXECUTABLE_NAME" -print 2>/dev/null | sort)
if [ -d "$APP/Contents/Frameworks" ]; then
  while read -r bundle; do
    [ -n "$bundle" ] || continue
    echo "==> signing nested bundle: $bundle"
    codesign --force "${SIGN_ARGS[@]}" "$bundle"
  done < <(find "$APP/Contents/Frameworks" -maxdepth 1 -type d -name '*.framework' -print | sort)
fi
codesign --force "${SIGN_ARGS[@]}" --entitlements "$REPO_ROOT/visualizer/visualizer/visualizer.entitlements" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
  python3 "$VISUALIZER_APPLE_HELPER" verify "$APP"
fi
SIGNER="$(visualizer_signer_of "$APP")"
EXPECTED_SIGNER="$VISUALIZER_SIGN_IDENTITY"
[ "$EXPECTED_SIGNER" = "-" ] && EXPECTED_SIGNER="adhoc"
if [ "$SIGNER" != "$EXPECTED_SIGNER" ]; then
  printf 'FAIL: the app is signed by "%s", expected "%s"\n' "$SIGNER" "$EXPECTED_SIGNER" >&2
  exit 1
fi

# --- identity record ---------------------------------------------------------
EXE="$APP/Contents/MacOS/$VISUALIZER_EXECUTABLE_NAME"
ARCHS_BUILT="$(lipo -archs "$EXE" 2>/dev/null || echo unknown)"
case "$ARCHS_BUILT" in
  *arm64*x86_64*|*x86_64*arm64*) : ;;
  *)
    printf 'FAIL: the release build is not universal — lipo -archs reports "%s", expected "%s"\n' \
      "$ARCHS_BUILT" "$VISUALIZER_REQUIRED_ARCHS" >&2
    exit 1 ;;
esac
IDENTITY="$CANDIDATE_DIR/build-identity.txt"
{
  echo "candidate id:        $CANDIDATE_ID"
  echo "built from commit:   $(git -C "$REPO_ROOT" rev-parse HEAD)"
  echo "worktree:            $REPO_ROOT"
  echo "git status:          clean committed tree"
  echo "app path:            $APP"
  echo "bundle id:           $(defaults read "$APP/Contents/Info" CFBundleIdentifier 2>/dev/null || plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")"
  echo "version/build:       $(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist") ($(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist"))"
  echo "minimum system:      $(plutil -extract LSMinimumSystemVersion raw "$APP/Contents/Info.plist" 2>/dev/null || echo unknown)"
  echo "executable archs:    $(lipo -archs "$EXE" 2>/dev/null || echo unknown)"
  echo "executable sha256:   $(shasum -a 256 "$EXE" | awk '{print $1}')"
  echo "bundle digest:       $(find "$APP" -type f -print0 | sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}')"
  echo "signature:           $VISUALIZER_SIGNING_LABEL (identity '$VISUALIZER_SIGN_IDENTITY', signer '$SIGNER')"
  echo "entitlements:        $(codesign -d --entitlements :- "$APP" 2>/dev/null | tr -d '\n\t ' | head -c 400)"
  echo "xcodebuild:          $(xcodebuild -version 2>/dev/null | head -1)"
  echo "swift:               $(swift --version 2>/dev/null | head -1)"
} > "$IDENTITY"

echo ""
echo "Built (NOT installed, NOT published): $APP"
sed -n '1,12p' "$IDENTITY"
