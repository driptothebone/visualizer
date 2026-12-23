#!/bin/bash
# The one Mac check before a merge or a release build: runs every test suite in the repository.
# New test files are picked up automatically, so nothing has to be added here by hand.
# Usage: bash scripts/check-all.sh
# Not covered: dashboard tests that need Playwright (see scripts/dashboard_screenshots.sh) and
# installed-app acceptance. Exit code 0 only when every step passed.
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$PWD
# Distribution tests refuse a temporary directory inside the checkout.
BASE=${TMPDIR:-/tmp}; BASE=${BASE%/}
case "$BASE" in "$ROOT"*) BASE=/tmp ;; esac
LOG=$(mktemp -d "$BASE/visualizer-check.XXXXXX") || exit 2
export TMPDIR="$LOG/tmp"; mkdir -p "$TMPDIR"
# Render tests write only inside TMPDIR. A render folder asked for elsewhere (CI keeps it as
# an artifact) is reached through a link in the new TMPDIR.
for var in VISUALIZER_RENDER_DIR VISUALIZER_ANALYTICS_RENDER_DIR VISUALIZER_PEER_RENDER_DIR; do
  dir=${!var:-}
  [ -n "$dir" ] || continue
  case "$dir" in "$TMPDIR"/*) continue ;; esac
  mkdir -p "$dir" && link="$TMPDIR/renders-$var" && ln -sfn "$dir" "$link" && export "$var=$link"
done
# The SwiftUI fixture compiles with the Xcode macOS SDK, not the Command Line Tools default.
export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
export PYTHONDONTWRITEBYTECODE=1

failed=()
step() {
  local name=$1; shift
  if "$@" > "$LOG/$name.log" 2>&1; then echo "PASS $name"; else echo "FAIL $name"; failed+=("$name"); fi
}

step swift-build swift build
step regression swift run --disable-sandbox RegressionTests
step swift-test env TZ=America/New_York swift test --filter 'PeerSessionViewTests|HermesIncrementalReadTests|AgentCLICoreTests'
sed -n '/^Blob World inactive window:/p' "$LOG/swift-test.log"
for f in scripts/tests/test_*.py; do
  m=$(basename "$f" .py)
  step "scripts.$m" python3 -B -m unittest "scripts.tests.$m"
done
step dashboard-server python3 -B -m unittest dashboard.test_server
# Compile the standalone source list and stubs, then render this run's Swift projection in the dashboard tests.
export QUOTA_TEST_SCRATCH="$LOG/quota-history"
step quota-history bash Tests/QuotaHistoryTests/run.sh
node_tests=()
for f in dashboard/test_*.mjs; do grep -q playwright "$f" || node_tests+=("$f"); done
step dashboard-node node --test "${node_tests[@]}"
step blob-world-web node --test Tests/BlobWorldWeb/*.test.js

echo "logs: $LOG"
if [ ${#failed[@]} -gt 0 ]; then echo "FAILED: ${failed[*]}"; exit 1; fi
echo "ALL PASSED"
