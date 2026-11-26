#!/bin/bash
# Owner-gated installation with ONE temporary pending acceptance transaction.
# Usage:
#   install-release.sh --candidate /path/visualizer.app --approval /path/receipt [--dry-run] [--launch]
#   install-release.sh --rollback --backup /managed/install/pending --approval /path/receipt [--dry-run] [--launch]
#   install-release.sh --finalize --approval /path/acceptance-receipt [--dry-run]
# Every action needs VISUALIZER_INSTALL_APPROVED=1 and a receipt naming exact
# executable bytes. Finalize verifies the accepted installation and moves ONLY
# this generated pending transaction to macOS Trash. No standing rollback pile.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/release-identity.sh"
APP_PATH="/Applications/my apps/visualizer.app"
ROLLBACK_ROOT="${VISUALIZER_ROLLBACK_ROOT:-$VISUALIZER_ROLLBACK_ROOT_DEFAULT}"
BACKUP_DIR="$ROLLBACK_ROOT/pending"
CANDIDATE="" APPROVAL="" BACKUP=""
DRY_RUN=0 ROLLBACK=0 FINALIZE=0 LAUNCH=0
fail() { printf 'REFUSED: %s\n' "$*" >&2; exit 78; }
while [ $# -gt 0 ]; do
  case "$1" in
    --candidate|--approval|--backup)
      [ $# -ge 2 ] && [ -n "$2" ] || fail "$1 needs a value"
      case "$1" in
        --candidate) CANDIDATE="$2" ;;
        --approval) APPROVAL="$2" ;;
        --backup) BACKUP="$2" ;;
      esac
      shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --rollback) ROLLBACK=1; shift ;;
    --finalize) FINALIZE=1; shift ;;
    --launch) LAUNCH=1; shift ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) fail "unknown argument: $1" ;;
  esac
done
[ "${VISUALIZER_INSTALL_APPROVED:-}" = 1 ] || fail "installation/closeout is owner-gated"
[ -n "$APPROVAL" ] && [ -f "$APPROVAL" ] || fail "--approval receipt required"
[ "$((ROLLBACK + FINALIZE))" -le 1 ] || fail "choose rollback OR finalize"
if [ "$ROLLBACK" -eq 1 ] || [ "$FINALIZE" -eq 1 ]; then
  [ -z "$CANDIDATE" ] || fail "candidate cannot be combined with rollback/finalize"
else
  [ -z "$BACKUP" ] || fail "backup is only valid for rollback/finalize"
fi
[ "$FINALIZE" -eq 0 ] || [ "$LAUNCH" -eq 0 ] || fail "finalize never launches"
[ -z "$BACKUP" ] || [ "$BACKUP" = "$BACKUP_DIR" ] || fail "backup must be the exact managed pending slot"

# Paths and the generated transaction manifest are data, NEVER sourced shell.
# Refuse ambiguous paths, symlink components/members, overlapping source/live
# paths and unknown top-level outputs before any replacement or Trash operation.
transaction() {
  python3 - "$1" "$ROLLBACK_ROOT" "$BACKUP_DIR" "$APP_PATH" "$CANDIDATE" "${2:-}" <<'PY'
import hashlib, json, os, stat, sys
from pathlib import Path
mode, root_s, slot_s, app_s, candidate_s, digest = sys.argv[1:]
def refuse(message):
    raise SystemExit('REFUSED: ' + message)
def safe_path(raw):
    p = Path(raw)
    if not p.is_absolute() or str(p) != raw or '..' in p.parts or '\n' in raw:
        refuse('non-canonical absolute path')
    for component in [p, *p.parents]:
        if component.is_symlink():
            refuse('symlink path component: ' + str(component))
    return p
def contained(a, b):
    return a == b or b in a.parents
def safe_tree(p):
    if not p.exists():
        return
    for member in [p, *p.rglob('*')]:
        kind = member.lstat().st_mode
        if not (stat.S_ISREG(kind) or stat.S_ISDIR(kind)):
            refuse('unsafe transaction member: ' + str(member))
root, slot, app = map(safe_path, (root_s, slot_s, app_s))
if root == Path('/') or root == Path.home() or len(root.parts) < 3:
    refuse('unsafe managed root')
if contained(root, app) or contained(app, root):
    refuse('managed root overlaps installed app')
if candidate_s:
    candidate = safe_path(candidate_s)
    if any(contained(a, b) or contained(b, a) for a, b in ((candidate, root), (candidate, app))):
        refuse('candidate overlaps transaction or installed app')
safe_tree(slot)
safe_tree(app)
manifest = slot / 'transaction.json'
def inventory(base=slot):
    return {str(p.relative_to(base)): ('directory' if p.is_dir() else hashlib.sha256(p.read_bytes()).hexdigest())
            for p in base.rglob('*') if p != manifest}
if mode == 'new':
    if slot.exists():
        refuse('pending acceptance exists; recover or finalize it first')
elif mode == 'create':
    manifest.write_text(json.dumps({'schema': 1, 'slot': str(slot), 'installed': str(app),
                                   'accepted_sha256': digest,
                                   'accepted_bundle': 'staged-visualizer.app'}) + '\n')
elif mode in ('read', 'update', 'seal', 'verify-installed'):
    if not manifest.is_file():
        refuse('missing generated transaction manifest; manual owner reconciliation required')
    data = json.loads(manifest.read_text())
    if data.get('schema') != 1 or data.get('slot') != str(slot) or data.get('installed') != str(app):
        refuse('manifest path mismatch')
    sha = data.get('accepted_sha256', '')
    if len(sha) != 64 or any(c not in '0123456789abcdef' for c in sha):
        refuse('invalid transaction hash')
    if data.get('accepted_bundle') not in ('visualizer.app', 'staged-visualizer.app'):
        refuse('invalid accepted bundle role')
    allowed = {'transaction.json', 'visualizer.app', 'staged-visualizer.app',
               'candidate-verify.txt', 'candidate-entitlements.plist', 'privacy-scan.txt', 'identity.txt'}
    if any(p.name not in allowed for p in slot.iterdir()):
        refuse('unknown output in pending transaction')
    if mode == 'seal':
        data['outputs'] = inventory()
        manifest.write_text(json.dumps(data) + '\n')
    elif data.get('outputs') != inventory():
        refuse('generated output inventory changed or transaction not sealed')
    if mode == 'read':
        print(sha)
    elif mode == 'update':
        data['accepted_sha256'] = digest
        data['accepted_bundle'] = 'visualizer.app'
        manifest.write_text(json.dumps(data) + '\n')
    elif mode == 'verify-installed':
        prefix = data['accepted_bundle'] + '/'
        expected = {key[len(prefix):]: value for key, value in data['outputs'].items()
                    if key.startswith(prefix)}
        if not expected or inventory(app) != expected:
            refuse('installed bundle differs from accepted transaction inventory')
PY
}

# Serialize installation, rollback and closeout. A stale lock is an explicit
# owner-reconciliation blocker, never automatically broken. Dry runs write none.
transaction paths
if [ "$DRY_RUN" -eq 0 ]; then
  mkdir -p "$ROLLBACK_ROOT"
  OPERATION_LOCK="$ROLLBACK_ROOT/.operation-lock"
  mkdir "$OPERATION_LOCK" || fail "another operation or unresolved lock exists"
  trap 'rmdir "$OPERATION_LOCK"' EXIT
fi
sha_of() { shasum -a 256 "$1/Contents/MacOS/$VISUALIZER_EXECUTABLE_NAME" | awk '{print $1}'; }
approved() {
  # Match a complete SHA token, not a substring of another digest.
  python3 - "$APPROVAL" "$1" <<'PY'
import re, sys
from pathlib import Path
raise SystemExit(0 if sys.argv[2] in re.findall(r'(?<![A-Za-z0-9])[0-9a-f]{64}(?![A-Za-z0-9])', Path(sys.argv[1]).read_text()) else 1)
PY
}
verify_bytes() {
  [ -d "$1" ] && [ ! -L "$1" ] || fail "app missing or symlink"
  [ -x "$1/Contents/MacOS/$VISUALIZER_EXECUTABLE_NAME" ] || fail "executable missing"
  codesign --verify --deep --strict "$1" || fail "signature verification failed"
  [ "$(sha_of "$1")" = "$2" ] || fail "executable differs from approved transaction"
}
record_identity() {
  printf 'path: %s\nexe sha256: %s\nsigner: %s\n' "$1" "$(sha_of "$1")" "$(visualizer_signer_of "$1")"
}

if [ "$FINALIZE" -eq 1 ]; then
  EXPECTED="$(transaction read)"
  approved "$EXPECTED" || fail "acceptance receipt does not name transaction bytes"
  verify_bytes "$APP_PATH" "$EXPECTED"
  transaction verify-installed
  if [ "$DRY_RUN" -eq 1 ]; then echo '(dry run: pending transaction would move to Trash; no writes)'; exit 0; fi
  # Finder performs a real Trash operation; no rm fallback, no blanket cleanup.
  osascript - "$BACKUP_DIR" <<'APPLESCRIPT'
on run argv
    tell application "Finder" to delete (POSIX file (item 1 of argv) as alias)
end run
APPLESCRIPT
  [ ! -e "$BACKUP_DIR" ] && [ ! -L "$BACKUP_DIR" ] || fail "Trash operation did not retire pending slot"
  echo 'Acceptance closed; generated recovery/staging outputs moved to Trash.'
  exit 0
fi

if [ "$ROLLBACK" -eq 1 ]; then
  [ "$BACKUP" = "$BACKUP_DIR" ] || fail "rollback requires --backup naming the managed pending slot"
  transaction read >/dev/null
  RESTORE="$BACKUP_DIR/visualizer.app"
  RESTORE_SHA="$(sha_of "$RESTORE")"
  approved "$RESTORE_SHA" || fail "receipt does not approve exact recovery bytes"
  verify_bytes "$RESTORE" "$RESTORE_SHA"
  if [ "$DRY_RUN" -eq 1 ]; then echo '(dry run: nothing replaced or written)'; exit 0; fi
  # Keep recovery available until restored bytes are explicitly accepted.
  osascript -e 'quit app "visualizer"' 2>/dev/null || true
  pkill -x visualizer 2>/dev/null || true
  sleep 1
  rm -rf "$APP_PATH"
  mkdir -p "$(dirname "$APP_PATH")"
  ditto "$RESTORE" "$APP_PATH"
  verify_bytes "$APP_PATH" "$RESTORE_SHA"
  transaction update "$RESTORE_SHA"
  if [ "$LAUNCH" -eq 1 ]; then open "$APP_PATH"; fi
  echo 'Rollback complete; pending acceptance remains. Finalize after owner acceptance.'
  exit 0
fi

[ -n "$CANDIDATE" ] && [ -d "$CANDIDATE" ] || fail "--candidate app required"
transaction new
CAND_SHA="$(sha_of "$CANDIDATE")"
approved "$CAND_SHA" || fail "receipt does not name exact candidate bytes"
verify_bytes "$CANDIDATE" "$CAND_SHA"
if [ "$DRY_RUN" -eq 1 ]; then
  echo '(dry run: hash/signature/path/gate checks only; full release verification runs on installation; no writes)'
  exit 0
fi
# mkdir (not -p) atomically claims the only slot; a failed transaction stays
# blocked for explicit recovery/reconciliation, never silently discarded.
mkdir -p "$ROLLBACK_ROOT"
mkdir "$BACKUP_DIR" || fail "pending transaction already exists"
transaction create "$CAND_SHA"
if [ "$VISUALIZER_SIGN_IDENTITY" = - ]; then
  cand_auth="$(codesign -dvv "$CANDIDATE" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
  if [ -n "$cand_auth" ]; then export VISUALIZER_SIGN_IDENTITY="$cand_auth"; fi
fi
bash "$SCRIPT_DIR/verify-release.sh" "$CANDIDATE" --report "$BACKUP_DIR/candidate-verify.txt" >/dev/null \
  || fail 'candidate failed full release verification; installed app untouched'
STAGED="$BACKUP_DIR/staged-visualizer.app"
ditto "$CANDIDATE" "$STAGED"
verify_bytes "$STAGED" "$CAND_SHA"
# Copy and verify the previous app BEFORE replacing it. No timestamped backups.
if [ -d "$APP_PATH" ]; then
  ditto "$APP_PATH" "$BACKUP_DIR/visualizer.app"
  verify_bytes "$BACKUP_DIR/visualizer.app" "$(sha_of "$APP_PATH")"
  record_identity "$BACKUP_DIR/visualizer.app" > "$BACKUP_DIR/identity.txt"
fi
transaction seal
transaction read >/dev/null
osascript -e 'quit app "visualizer"' 2>/dev/null || true
pkill -x visualizer 2>/dev/null || true
sleep 1
rm -rf "$APP_PATH"
mkdir -p "$(dirname "$APP_PATH")"
ditto "$STAGED" "$APP_PATH"
verify_bytes "$APP_PATH" "$CAND_SHA"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister"
if [ -x "$LSREGISTER" ]; then "$LSREGISTER" -f "$APP_PATH"; fi
if [ "$LAUNCH" -eq 1 ]; then open "$APP_PATH"; fi
record_identity "$APP_PATH"
echo "Installed; temporary recovery/staging at $BACKUP_DIR. Finalize only after owner acceptance."
