#!/bin/bash
# One-shot setup of the visualizer dashboard service on a peer Mac.
#
# Run from a directory containing server.py and index.html:
#   bash setup-peer-dashboard.sh
# Override VISUALIZER_DASHBOARD_DEST to choose a different local data directory.
#
# What it does — no manual Services Hub form-filling needed:
#   1. Copies server.py + index.html to ~/Tools/visualizer-dashboard
#      (running Python straight out of iCloud is flaky — FileProvider).
#   2. Picks a working python3 (homebrew first, system second) and verifies it.
#   3. Writes the Services Hub manifest into
#      ~/.config/services-hub/services-enabled/com-local-dashboard.json
#      with autostart on. The hub discovers manifests in that folder on launch —
#      this is the SAME mechanism the main Mac's dashboard uses.
# Afterwards: quit and relaunch Services Hub; the "Dashboard" toggle appears and
# starts on its own. If the hub asks to trust the new service, accept.
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${VISUALIZER_DASHBOARD_DEST:-$HOME/Tools/visualizer-dashboard}"
HUB_DIR="${VISUALIZER_SERVICES_HUB_DIR:-$HOME/.config/services-hub/services-enabled}"

for f in server.py index.html; do
    [ -f "$SRC/$f" ] || { echo "!! $f not found next to this script ($SRC)" >&2; exit 1; }
done

mkdir -p "$DEST" "$HUB_DIR"
cp "$SRC/server.py" "$SRC/index.html" "$DEST/"
# Blob World embed assets (Route A): carry the scene's web app into the deployed
# dashboard service so /blobworld serves it on :8077. Older staged copies that
# predate the embed keep working (the scene simply reports unavailable).
if [ -d "$SRC/BlobWorldWeb" ]; then
    rm -rf "$DEST/BlobWorldWeb"
    cp -R "$SRC/BlobWorldWeb" "$DEST/BlobWorldWeb"
fi
# Home-screen install files (PWA manifest and icons).
if [ -d "$SRC/pwa" ]; then
    rm -rf "$DEST/pwa"
    cp -R "$SRC/pwa" "$DEST/pwa"
fi

PY="/opt/homebrew/bin/python3"
[ -x "$PY" ] || PY="/usr/bin/python3"
if ! "$PY" -c 'import http.server' >/dev/null 2>&1; then
    echo "!! $PY cannot run (Command Line Tools missing?). Install python3, then rerun." >&2
    exit 1
fi

cat > "$HUB_DIR/com-local-dashboard.json" <<EOF
{
  "schema_version": 1, "id": "com.local.dashboard", "name": "Dashboard",
  "category": "Servers",
  "command": "$PY",
  "args": ["$DEST/server.py", "--host", "0.0.0.0", "--port", "8077"],
  "cwd": "$DEST",
  "autostart": true, "restart": "on-failure",
  "stop": { "strategy": "sigterm", "timeout_seconds": 10, "fallback": "port" },
  "healthcheck": { "type": "tcp", "host": "127.0.0.1", "port": 8077 }
}
EOF

echo "Done."
echo "  files:    $DEST"
echo "  manifest: $HUB_DIR/com-local-dashboard.json"
echo "  python:   $PY"
echo
echo "Next: QUIT and RELAUNCH Services Hub. The 'Dashboard' service appears and"
echo "autostarts. Verify:  curl http://localhost:8077/api/state"
echo "(A 404 there just means the visualizer app isn't running yet on this Mac.)"
