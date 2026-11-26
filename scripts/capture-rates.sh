#!/bin/bash
# Captures Claude Code statusLine data (rate limits, context window) to per-session files.
# Called automatically by Claude Code's statusLine feature via stdin.
# Each session writes its own file so sessions don't overwrite each other's data.
#
# This is the ONLY source of the 5h / weekly rate-limit bars in the visualizer:
# Claude Code pipes its statusLine JSON (which contains a `rate_limits` object) to
# this script, which atomically stores it under ~/Library/Application Support/visualizer/.
VIS_DIR="$HOME/Library/Application Support/visualizer"
mkdir -p "$VIS_DIR"
chmod 700 "$VIS_DIR"
/usr/bin/python3 -c '
import hashlib
import json
import os
import re
import sys
import tempfile

directory = sys.argv[1]
raw = sys.stdin.buffer.read()
try:
    payload = json.loads(raw)
except (json.JSONDecodeError, UnicodeDecodeError):
    sys.exit(0)

session_id = payload.get("session_id") if isinstance(payload, dict) else None
if isinstance(session_id, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,128}", session_id):
    safe_id = session_id
elif session_id is None:
    safe_id = "unknown"
else:
    encoded = json.dumps(session_id, ensure_ascii=False, sort_keys=True).encode("utf-8")
    safe_id = "encoded-" + hashlib.sha256(encoded).hexdigest()[:32]

target = os.path.join(directory, f"rate-limits-{safe_id}.json")
fd, temporary = tempfile.mkstemp(prefix=".rate-limits-", suffix=".tmp", dir=directory)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "wb") as output:
        fd = -1
        output.write(raw)
        output.flush()
        os.fsync(output.fileno())
    os.replace(temporary, target)
    directory_fd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
finally:
    if fd >= 0:
        os.close(fd)
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
' "$VIS_DIR"
