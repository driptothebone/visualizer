#!/bin/bash
# Web dashboard screenshot comparison (issue #43): both themes, desktop and
# phone width, against the committed baselines in
# Tests/Fixtures/dashboard-screenshots/. Fixture data only; nothing listens on
# a port and nothing installed is touched.
#
# Usage:
#   bash scripts/dashboard_screenshots.sh            compare (exit 1 on a mismatch)
#   bash scripts/dashboard_screenshots.sh --update   rewrite the baselines
#
# Captures run in the pinned official Playwright container so a local run and
# the manual GitHub workflow (.github/workflows/dashboard-screenshots.yml) use
# the same browser build and fonts. Locally this needs Docker (Colima is fine).
# Playwright is installed into a temporary folder inside the container only; it
# is not an app or repository dependency. On a mismatch, the baseline, the new
# capture and a diff image are left in .build/dashboard-screenshots/.
set -euo pipefail

# Keep the image tag, the digest and PLAYWRIGHT_VERSION in step with the
# workflow file; the browser in the image must match the npm package.
IMAGE="mcr.microsoft.com/playwright:v1.61.1-noble@sha256:5b8f294aff9041b7191c34a4bab3ac270157a28774d4b0660e9743297b697e48"
PLAYWRIGHT_VERSION="1.61.1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

for arg in "$@"; do
  case "$arg" in
    --update) ;;
    *) echo "usage: bash scripts/dashboard_screenshots.sh [--update]" >&2; exit 64 ;;
  esac
done

if [ "${DASHBOARD_SHOTS_IN_CONTAINER:-}" != "1" ]; then
  if ! command -v docker >/dev/null 2>&1; then
    echo "dashboard_screenshots: Docker is needed to run the pinned browser (start Colima first)" >&2
    exit 69
  fi
  exec docker run --rm --init --ipc=host \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e DASHBOARD_SHOTS_IN_CONTAINER=1 \
    -v "$REPO_ROOT:/work" -w /work "$IMAGE" \
    bash scripts/dashboard_screenshots.sh "$@"
fi

PW_DIR="$(mktemp -d)"
trap 'rm -rf "$PW_DIR"' EXIT
npm install --prefix "$PW_DIR" --no-save --no-audit --no-fund --no-update-notifier --ignore-scripts --loglevel=error \
  "playwright@$PLAYWRIGHT_VERSION" >/dev/null
cd "$REPO_ROOT"
PLAYWRIGHT_MODULE="$PW_DIR/node_modules/playwright/index.mjs" node dashboard/test_drilldown_browser.mjs
PLAYWRIGHT_MODULE="$PW_DIR/node_modules/playwright/index.mjs" node scripts/dashboard_screenshots.mjs "$@"
