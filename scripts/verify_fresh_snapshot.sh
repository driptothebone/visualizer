#!/bin/bash
# Phase 1 fresh-snapshot gate — proves the EXACT allowlisted source export
# builds and passes its tests with no dependency on this worktree, untracked
# files, another checkout, build caches or private notes.
#
# Usage:
#   bash scripts/verify_fresh_snapshot.sh [--keep] [--with-xcode] [--commit <sha> | --worktree]
#
#   --keep        keep the export directory and print its path (default: remove it)
#   --with-xcode  compile and scan the universal Release app and CLI without signing
#   --commit      export a specific commit instead of HEAD
#   --worktree    review uncommitted files (dry run only)
# Without .git, validates the history-free source archive containing this script.
#
# By default Git checkouts export committed bytes only. --worktree is an explicit
# candidate audit, not proof of a committed release. Source archives need no Git.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ALLOWLIST="$SCRIPT_DIR/release-allowlist.txt"

KEEP=0
WITH_XCODE=0
EXPORT_ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP=1; shift ;;
    --with-xcode) WITH_XCODE=1; shift ;;
    --commit) [ $# -ge 2 ] || exit 64; EXPORT_ARGS+=(--commit "$2"); shift 2 ;;
    --worktree) EXPORT_ARGS+=(--worktree); shift ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) printf 'unknown argument: %s\n' "$1" >&2; exit 64 ;;
  esac
done

TMP="$(mktemp -d "${TMPDIR:-/tmp}/visualizer-fresh-snapshot.XXXXXX")"
PASSED=0
cleanup() {
  status=$?
  # Build caches never belong to a source export, including --keep failures.
  rm -rf "$TMP/swift-build" "$TMP/module-cache" "$TMP/xcode-compile-check"
  if [ "$KEEP" -ne 1 ] || [ "$PASSED" -ne 1 ]; then rm -rf "$TMP"; fi
  exit "$status"
}
trap cleanup EXIT
SRC="$TMP/src"
if [ "${#EXPORT_ARGS[@]}" -gt 0 ]; then
  python3 "$SCRIPT_DIR/export_public_snapshot.py" "$SRC" "${EXPORT_ARGS[@]}"
else
  python3 "$SCRIPT_DIR/export_public_snapshot.py" "$SRC"
fi
export PYTHONDONTWRITEBYTECODE=1
export CLANG_MODULE_CACHE_PATH="$TMP/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$TMP/module-cache"
export VISUALIZER_HERMES_WIRE_FIXTURE="$TMP/hermes-projected-wire.json"

# ---------------------------------------------------------------- privacy gate --
echo "==> strict privacy scan (fresh export)"
python3 "$SRC/scripts/scan_release_privacy.py" --kind release-tree --strict \
  --require-history-free --fail-on-uninspectable --max-file-bytes 67108864 \
  --max-findings-per-file 10000 \
  --allowlist "$SRC/scripts/release-privacy-source-allowlist.json" "$SRC"

# ------------------------------------------------------------------- tests ---
cd "$SRC"
SCRATCH="$TMP/swift-build"

FAILED=0
check() {
  if "$@"; then return 0; else
    result=$?
    printf 'FAIL: gate command exited %s: %s\n' "$result" "$*" >&2
    FAILED=1
  fi
}
echo "==> export regression tests (fresh export)"
check python3 -m unittest scripts.tests.test_public_snapshot

echo "==> public documentation links and setup contracts (fresh export)"
check python3 -m unittest scripts.tests.test_public_docs

echo "==> Hermes metadata SQL and read-only reader regressions (fresh export)"
check python3 -m unittest scripts.tests.test_hermes_conversation_sql scripts.tests.test_hermes_sqlite_reader

echo "==> swift build (fresh export)"
if swift build --disable-sandbox --scratch-path "$SCRATCH"; then
  # Again, now against this build: the docs check's copy of the CLI parser
  # must agree with the real one (it fails, not skips, if the file is missing).
  echo "==> public documentation against the built command-line tool (fresh export)"
  check env VISUALIZER_CLI_BINARY="$SCRATCH/debug/visualizer-api" python3 -m unittest scripts.tests.test_public_docs
  echo "==> release source regression checks (fresh export)"
  check env VISUALIZER_RELEASE_FOCUSED_TESTS=1 swift run --disable-sandbox --scratch-path "$SCRATCH" RegressionTests
  echo "==> swift run RegressionTests (fresh export)"
  check swift run --disable-sandbox --scratch-path "$SCRATCH" RegressionTests
  echo "==> native peer/materialization/scanner lifecycle and render tests (fresh export)"
  check env TZ=America/New_York swift test --disable-sandbox --scratch-path "$SCRATCH" --filter PeerSessionViewTests
else
  FAILED=1
fi

echo "==> node --test Tests/BlobWorldWeb/*.test.js (fresh export)"
check node --test Tests/BlobWorldWeb/*.test.js

echo "==> dashboard JavaScript unit tests (fresh export)"
check node --test dashboard/test_index_formatting.mjs dashboard/test_inline_scripts.mjs \
  dashboard/test_provider_order.mjs dashboard/test_session_collapse.mjs dashboard/test_usage_history.mjs \
  dashboard/test_usage_pricing_gaps.mjs dashboard/test_private_usage_labels.mjs dashboard/test_hermes_transport.mjs

echo "==> python3 -m unittest dashboard.test_server (fresh export)"
check python3 -m unittest dashboard.test_server

echo "==> plutil -lint visualizer/visualizer/Info.plist (fresh export)"
check plutil -lint visualizer/visualizer/Info.plist

echo "==> swift package show-dependencies (fresh export)"
check swift package --disable-sandbox --scratch-path "$SCRATCH" show-dependencies --format json > "$TMP/dependencies.json"
check python3 -c 'import json,sys; d=json.load(sys.stdin); deps=d.get("dependencies") or []; sys.exit(1) if deps else print("no remote package dependencies")' < "$TMP/dependencies.json"

if [ "$WITH_XCODE" -eq 1 ]; then
  echo "==> universal Release app and CLI (fresh export)"
  python3 scripts/bounded_build.py guard
  DERIVED="$TMP/xcode-compile-check"
  xcodebuild -project visualizer/visualizer.xcodeproj -scheme visualizer \
    -destination 'generic/platform=macOS' -configuration Release \
    ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build
  # Inspect the finished binaries while they are still disposable. Even
  # --keep removes this directory, including the CLI build and bundle copy.
  . "$SRC/scripts/macos-bundle.sh"
  APP="$DERIVED/visualizer.app"
  ditto "$DERIVED/Build/Products/Release/visualizer.app" "$APP"
  visualizer_prepare_executables "$SRC" "$APP" "$DERIVED/cli"
  visualizer_scan_unsigned_bundle "$SRC/scripts" "$APP" "$DERIVED/privacy-scan.txt"
fi

[ "$FAILED" -eq 0 ] || { echo "Fresh-snapshot gate FAILED" >&2; exit 1; }
PASSED=1
if [ "$KEEP" -eq 1 ]; then
  echo ""
  echo "Fresh-snapshot gate PASSED — export kept at $SRC"
else
  echo ""
  echo "Fresh-snapshot gate PASSED (export removed; re-run with --keep to inspect it)"
fi
