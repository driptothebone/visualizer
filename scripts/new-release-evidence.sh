#!/bin/bash
# Phase 1 release evidence scaffold.
#
# The Visualizer release receipt and the app-specific migration test are OUTPUT
# artifacts: they describe one exact candidate, they are never edited by the
# product, and they must not live in the tracked repository (a receipt is not
# source). This script creates their home OUTSIDE the worktree and copies the
# Phase 1 templates in, so every candidate's evidence has a stable, greppable
# path that the receipt itself can name.
#
# Usage:
#   bash scripts/new-release-evidence.sh --candidate-id <id> [--commit <sha>]
#                                       [--templates <dir>] [--evidence-root <dir>]
#
# Candidate id convention (phase-1 README): <app>-<version>-<build>-<UTC stamp>-<source-short-hash>
#   e.g. visualizer-1.0-2-20260920T2140Z-6a1de293
#
# It creates nothing inside the repository, touches no build output, installs
# nothing, publishes nothing and deletes nothing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/release-identity.sh"

CANDIDATE_ID=""
COMMIT="HEAD"
TEMPLATE_DIR="${VISUALIZER_PHASE1_TEMPLATES:-${HOME:-/tmp}/.hermes/plans/phase-1-public-release/templates}"
while [ $# -gt 0 ]; do
  case "$1" in
    --candidate-id) CANDIDATE_ID="${2:-}"; shift 2 ;;
    --commit) COMMIT="${2:-}"; shift 2 ;;
    --templates) TEMPLATE_DIR="${2:-}"; shift 2 ;;
    --evidence-root) VISUALIZER_EVIDENCE_ROOT="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) printf 'unknown argument: %s\n' "$1" >&2; exit 64 ;;
  esac
done
[ -n "$CANDIDATE_ID" ] || { printf 'REFUSED: --candidate-id is required\n' >&2; exit 64; }

EVIDENCE_ROOT="${VISUALIZER_EVIDENCE_ROOT:-$VISUALIZER_EVIDENCE_ROOT_DEFAULT}"
case "$EVIDENCE_ROOT" in
  "$REPO_ROOT"|"$REPO_ROOT"/*)
    printf 'REFUSED: evidence root is inside the tracked repository: %s\n' "$EVIDENCE_ROOT" >&2
    exit 1
    ;;
esac
EVIDENCE_DIR="$EVIDENCE_ROOT/$CANDIDATE_ID"
[ ! -e "$EVIDENCE_DIR" ] || { printf 'REFUSED: evidence directory already exists: %s\n' "$EVIDENCE_DIR" >&2; exit 1; }

SHA="$(git -C "$REPO_ROOT" rev-parse "$COMMIT")"
TREE="$(git -C "$REPO_ROOT" rev-parse "$SHA^{tree}")"
STATUS="$(git -C "$REPO_ROOT" status --porcelain | wc -l | tr -d ' ')"

mkdir -p "$EVIDENCE_DIR"
for template in RELEASE-RECEIPT.md MIGRATION-TEST.md; do
  if [ -f "$TEMPLATE_DIR/$template" ]; then
    cp "$TEMPLATE_DIR/$template" "$EVIDENCE_DIR/$template"
  else
    printf '# %s (template not found at %s)\n' "$template" "$TEMPLATE_DIR" > "$EVIDENCE_DIR/$template"
  fi
done

cat > "$EVIDENCE_DIR/IDENTITY.txt" <<EOF
candidate-id: $CANDIDATE_ID
bundle-id: $VISUALIZER_BUNDLE_ID
version: $VISUALIZER_MARKETING_VERSION
build: $VISUALIZER_BUILD_VERSION
display-version: $VISUALIZER_VERSION_LABEL
minimum-macos: $VISUALIZER_MIN_MACOS
architectures: $VISUALIZER_REQUIRED_ARCHS
signature-state: ad-hoc, unnotarized, no Developer ID
commit: $SHA
tree: $TREE
dirty-file-count-at-scaffold: $STATUS
worktree: $REPO_ROOT
evidence-dir: $EVIDENCE_DIR
templates: $TEMPLATE_DIR
EOF

printf 'Created release evidence scaffold (nothing in the repository was touched):\n'
printf '  %s\n' "$EVIDENCE_DIR"
printf '  %s\n' "$EVIDENCE_DIR/RELEASE-RECEIPT.md"
printf '  %s\n' "$EVIDENCE_DIR/MIGRATION-TEST.md"
printf '  %s\n' "$EVIDENCE_DIR/IDENTITY.txt"
