#!/usr/bin/env python3
"""visualizer mobile dashboard server.

Zero dependencies — uses Python stdlib only.
Reads ~/Library/Application Support/visualizer/state.json and serves it alongside the dashboard UI.

Usage:
    python3 dashboard/server.py [--host 0.0.0.0] [--port 8077]

This retained server is owned and launched externally by the standalone
Services app; visualizer is a connect-only client and never starts or
manages this process. The server binds to all interfaces (0.0.0.0) so that
authenticated Tailscale peers can reach the mobile dashboard at the host's
Tailscale IP (100.64.0.0/10 CGNAT range).
A strict per-request peer-IP allowlist enforced inside `DashboardHandler`
prevents `/api/state` and the dashboard UI from being served to anyone
outside loopback or the Tailscale mesh — public wifi/ethernet clients
(192.168.x.x, 10.x.x.x, etc.) receive HTTP 403 even though the socket
accepts the connection (F-028 data-exposure concern stays closed at the
handler layer; F-032 restores the 2-month Tailscale mobile workflow that
the localhost-only bind had broken).

"""

import argparse
import base64
import binascii
import errno
import hashlib
import ipaddress
import json
import math
import os
import plistlib
import re
import secrets
import socket
import stat
import threading
import time
import unicodedata
from datetime import datetime
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit


STATE_PATH = Path.home() / "Library" / "Application Support" / "visualizer" / "state.json"
DASHBOARD_DIR = Path(__file__).parent
PREFERENCES_PATH = Path.home() / "Library" / "Preferences" / "com.driptothebone.visualizer.plist"
MAX_PEER_STATE_BYTES = 8 * 1024 * 1024

# Plan 8 pass 2: the app writes its privacy-reduced usage summary (completed
# accounting periods, aggregates only) to its OWN file and this server serves it
# on its OWN route with its OWN byte bound. It is deliberately NOT spliced into
# `_read_local_state` or the combined machine payload — the peer-shared
# `/api/state` / `/api/dashboard-state` documents stay exactly the size they
# were, so a peer poll can never carry usage cross-machine.
USAGE_STATE_PATH = Path.home() / "Library" / "Application Support" / "visualizer" / "usage-summary.json"
MAX_USAGE_STATE_BYTES = 2 * 1024 * 1024

# s127: the app's day-by-day usage history (UsageHistoryDocument, written by
# UsageHistoryPublisher) for the page's "Usage history" chart. Same contract as
# the usage summary above: its OWN file, its OWN route (`/api/usage-history`),
# its OWN byte bound (mirrors UsageHistoryDocument.maximumBytes), served to the
# same peer-IP allowlist, and never spliced into `/api/state`,
# `/api/dashboard-state` or the peer fetch, so it can never cross machines.
USAGE_HISTORY_PATH = Path.home() / "Library" / "Application Support" / "visualizer" / "usage-history.json"
MAX_USAGE_HISTORY_BYTES = 4 * 1024 * 1024
USAGE_HISTORY_GENERATOR = "visualizer.usage-history"


# Blob World embed (Route A): the dashboard serves the SAME bundled web assets
# the visualizer app uses (repo: visualizer/visualizer/BlobWorldWeb) so the real
# animated scene is reachable from :8077 over Tailscale. The assets are static
# and read-only; the scene polls /state (local machine only — peer rows never
# enter the on-disk export, so no A<->B echo loop is possible here).
BLOB_WORLD_ROUTE = "/blobworld"
BLOB_WORLD_MAX_FILE_BYTES = 8 * 1024 * 1024  # mirrors BlobWorldHTTPServer cap
# Module-level override for the BlobWorldWeb web root. None (the default)
# resolves lazily through `_blob_world_root_candidates`, so a deployment can
# point the route at another copy without editing this file.
BLOB_WORLD_WEB_ROOT = None

MAX_PEER_HEADER_BYTES = 64 * 1024
MAX_PEER_SESSIONS = 64
MAX_PEER_CHILDREN_PER_SESSION = 64
MAX_PEER_ACTIVE_TOOLS_PER_SESSION = 64
MAX_PEER_PROVIDER_ENTRIES = 16
MAX_PEER_STRING_BYTES = 4 * 1024
MAX_PEER_CONTAINER_ENTRIES = 256
MAX_PEER_TOTAL_NODES = 65_536
MAX_PEER_NESTING_DEPTH = 32
PEER_FETCH_TIMEOUT = 2.0
PEER_SNAPSHOT_STALE_AFTER = 180.0

# Peer-IP allowlist for /api/state and the dashboard UI. The TCP socket may
# accept connections from any interface (so Tailscale 100.x.y.z reaches us),
# but the handler refuses to serve anything to non-allowlisted peers. Public
# wifi/ethernet LAN ranges are deliberately absent — F-028 stays closed.
_ALLOWED_NETWORKS = (
    ipaddress.ip_network("127.0.0.0/8"),          # IPv4 loopback
    ipaddress.ip_network("::1/128"),              # IPv6 loopback
    ipaddress.ip_network("100.64.0.0/10"),        # Tailscale CGNAT (IPv4)
    ipaddress.ip_network("fd7a:115c:a1e0::/48"),  # Tailscale ULA (IPv6)
)

def _allowed_peer_host(host: str) -> bool:
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        # Hostnames would require DNS resolution and destination-IP pinning to
        # prevent rebinding/search-domain SSRF. The dashboard therefore accepts
        # only canonical IP literals from explicitly allowed local networks.
        return False
    return any(address in network for network in _ALLOWED_NETWORKS)


def _validate_peer_state(state):
    """Reject peer JSON that can expand into an unbounded browser object graph."""
    if not isinstance(state, dict):
        raise ValueError("peer state must be an object")

    seen = [0]

    def walk(value, depth=0):
        if depth > MAX_PEER_NESTING_DEPTH:
            raise ValueError("peer state nesting too deep")
        seen[0] += 1
        if seen[0] > MAX_PEER_TOTAL_NODES:
            raise ValueError("peer state has too many decoded values")
        if isinstance(value, str):
            if len(value.encode("utf-8")) > MAX_PEER_STRING_BYTES:
                raise ValueError("peer state string too large")
            return
        if isinstance(value, float) and not math.isfinite(value):
            raise ValueError("peer state number must be finite")
        if value is None or isinstance(value, (bool, int, float)):
            return
        if isinstance(value, list):
            if len(value) > MAX_PEER_CONTAINER_ENTRIES:
                raise ValueError("peer state array too large")
            for entry in value:
                walk(entry, depth + 1)
            return
        if isinstance(value, dict):
            if len(value) > MAX_PEER_CONTAINER_ENTRIES:
                raise ValueError("peer state object too large")
            for key, entry in value.items():
                if not isinstance(key, str) or len(key.encode("utf-8")) > MAX_PEER_STRING_BYTES:
                    raise ValueError("peer state key too large")
                walk(entry, depth + 1)
            return
        raise ValueError("peer state contains an unsupported value")

    walk(state)
    sessions = state.get("sessions", [])
    if not isinstance(sessions, list) or len(sessions) > MAX_PEER_SESSIONS:
        raise ValueError("peer session count exceeds the limit")
    def validate_session(session):
        if not isinstance(session, dict):
            raise ValueError("peer session must be an object")
        children = session.get("children", [])
        active_tools = session.get("activeTools", [])
        if not isinstance(children, list) or len(children) > MAX_PEER_CHILDREN_PER_SESSION:
            raise ValueError("peer child count exceeds the limit")
        if not isinstance(active_tools, list) or len(active_tools) > MAX_PEER_ACTIVE_TOOLS_PER_SESSION:
            raise ValueError("peer active-tool count exceeds the limit")
        for child in children:
            validate_session(child)

    for session in sessions:
        validate_session(session)
    for key in ("rateLimits", "weekly"):
        providers = state.get(key, {})
        if not isinstance(providers, dict) or len(providers) > MAX_PEER_PROVIDER_ENTRIES:
            raise ValueError("peer provider count exceeds the limit")
    return state


def _clamp_local_state(value, depth=0, seen=None):
    """Degrade the LOCAL lane instead of rejecting it (the s109 lesson:
    collections degrade, payload-scale limits reject).

    The local state.json is written by our own exporter, so an over-bound
    value there is version drift, not abuse — e.g. a session crossing 64
    children (the real Hermes 69-children incident) or a long goalObjective
    crossing the 4 KB string bound. Rejecting the whole payload blacked out
    the entire dashboard while the exporter kept writing valid JSON.
    Payload-scale limits (total bytes, node count, nesting depth) still
    raise: those are abuse shapes, never drift. Returns (clamped, changed).
    """
    if seen is None:
        seen = [0]
    if depth > MAX_PEER_NESTING_DEPTH:
        raise ValueError("local state nesting too deep")
    seen[0] += 1
    if seen[0] > MAX_PEER_TOTAL_NODES:
        raise ValueError("local state has too many decoded values")
    if isinstance(value, str):
        raw = value.encode("utf-8")
        if len(raw) > MAX_PEER_STRING_BYTES:
            return raw[:MAX_PEER_STRING_BYTES].decode("utf-8", errors="ignore"), True
        return value, False
    if isinstance(value, list):
        changed = len(value) > MAX_PEER_CONTAINER_ENTRIES
        out = []
        for item in value[:MAX_PEER_CONTAINER_ENTRIES]:
            clamped, item_changed = _clamp_local_state(item, depth + 1, seen)
            changed = changed or item_changed
            out.append(clamped)
        return out, changed
    if isinstance(value, dict):
        changed = len(value) > MAX_PEER_CONTAINER_ENTRIES
        out = {}
        for key, item in list(value.items())[:MAX_PEER_CONTAINER_ENTRIES]:
            if not isinstance(key, str) or len(key.encode("utf-8")) > MAX_PEER_STRING_BYTES:
                changed = True
                continue
            clamped, item_changed = _clamp_local_state(item, depth + 1, seen)
            changed = changed or item_changed
            out[key] = clamped
        return out, changed
    return value, False


def _clamp_local_sessions(state):
    """Apply the per-session caps by truncation rather than rejection."""
    changed = False
    sessions = state.get("sessions")
    if isinstance(sessions, list) and len(sessions) > MAX_PEER_SESSIONS:
        state["sessions"] = sessions[:MAX_PEER_SESSIONS]
        changed = True

    def clamp_session(session):
        nonlocal changed
        if not isinstance(session, dict):
            return
        children = session.get("children")
        if isinstance(children, list) and len(children) > MAX_PEER_CHILDREN_PER_SESSION:
            session["children"] = children[:MAX_PEER_CHILDREN_PER_SESSION]
            changed = True
        tools = session.get("activeTools")
        if isinstance(tools, list) and len(tools) > MAX_PEER_ACTIVE_TOOLS_PER_SESSION:
            session["activeTools"] = tools[:MAX_PEER_ACTIVE_TOOLS_PER_SESSION]
            changed = True
        for child in session.get("children", []) if isinstance(session.get("children"), list) else []:
            clamp_session(child)

    for session in state.get("sessions", []) if isinstance(state.get("sessions"), list) else []:
        clamp_session(session)
    return changed


# Same UTF-8 JSON write/read limit as Swift T3DashboardTitles.maximumBytes.
_DASHBOARD_TITLES_MAX_BYTES = 512 * 1024


def _with_t3_titles(source, data, state):
    """Restore bounded names only for this exact legacy export generation."""
    folder = source.with_name("dashboard-titles")
    path = folder / "state-t3-titles.json"
    try:
        if folder.is_symlink() or path.is_symlink() or not path.is_file():
            return
        with path.open("rb") as f:
            raw = f.read(_DASHBOARD_TITLES_MAX_BYTES + 1)
        if len(raw) > _DASHBOARD_TITLES_MAX_BYTES:
            return
        companion = json.loads(raw)
        if not isinstance(companion, dict):
            return
        titles = companion.get("titles")
        if not isinstance(titles, list) or len(titles) > 64:
            return
        if companion.get("stateSHA256") != hashlib.sha256(data).hexdigest():
            return
    except (OSError, ValueError, RecursionError):
        return

    # The native writer applies DashboardSafeLabel before persisting names.
    # Read only bounded labels; do not treat the companion as raw state rows.
    def safe_name(name):
        return (isinstance(name, str) and bool(name.strip()) and not name.strip().startswith("/")
                and "\\" not in name and len(name.encode("utf-8", "surrogatepass")) <= 256
                and not any(unicodedata.category(c) in ("Cc", "Cs") for c in name))

    by_key = {}
    for entry in titles:
        if not isinstance(entry, dict):
            continue
        provider, sid = entry.get("provider"), entry.get("id")
        if provider not in ("claude", "codex", "opencode", "hermes") or not isinstance(sid, str):
            continue
        key = (provider, sid)
        by_key[key] = None if key in by_key else entry

    for row in state["sessions"]:
        if row.get("role") != "session":
            continue
        provider, sid = row.get("provider"), row.get("id")
        entry = by_key.get((provider, sid)) if isinstance(provider, str) and isinstance(sid, str) else None
        if entry is None:
            continue
        title, ordinary = entry.get("title"), entry.get("ordinary")
        t3_id = (re.fullmatch(r"ses_[A-Za-z0-9]{1,124}", sid) if provider == "opencode"
                 else provider in ("claude", "codex") and re.fullmatch(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", sid))
        if t3_id and safe_name(title):
            row["displayName"], row["displayNameSource"] = title, "t3"
        elif title is None and safe_name(ordinary):
            row["displayName"] = ordinary
            row.pop("displayNameSource", None)

        scope, named = row.get("hermesConversation"), entry.get("scope")
        if provider == "hermes" and isinstance(scope, dict) and isinstance(named, dict):
            keys = ("profileID", "kind", "ordinal")
            if _valid_hermes_scope(scope) and all(scope.get(field) == named.get(field) for field in keys):
                label, name = named.get("profileLabel"), named.get("title")
                if safe_name(label):
                    restored = {field: scope[field] for field in keys if field in scope}
                    restored["profileLabel"] = label
                    if safe_name(name):
                        restored["title"] = name
                    row["hermesConversation"] = restored
                    row["displayName"] = _hermes_alias(restored)

        children = entry.get("children")
        # As in Swift, the generation-matched export defines which children
        # can have labels. Use only the retained rows after the peer wire clamp;
        # an export can contain more child labels than that clamp keeps.
        if isinstance(children, dict) and isinstance(row.get("children"), list):
            for child in row["children"]:
                if isinstance(child, dict) and child.get("provider") == provider and isinstance(child.get("id"), str):
                    name = children.get(child["id"])
                    if safe_name(name):
                        child["displayName"] = name
                        child.pop("displayNameSource", None)


def _valid_hermes_scope(scope):
    profile = scope.get("profileID")
    return (isinstance(profile, str) and re.fullmatch(r"hermes-profile-[0-9a-f]{64}", profile)
            and scope.get("kind") in ("conversation", "unresolved", "placeholder"))


def _hermes_alias(scope):
    ordinal = scope.get("ordinal")
    return f'{scope["profileLabel"]} {ordinal}' if type(ordinal) is int and ordinal > 0 else scope["profileLabel"]


def _peer_share_session_names(path=None):
    """The retained server reads the same opt-in; missing/invalid means off."""
    try:
        with Path(PREFERENCES_PATH if path is None else path).open("rb") as handle:
            values = plistlib.load(handle)
        return isinstance(values, dict) and values.get("peerShareSessionNames") is True
    except (OSError, ValueError, plistlib.InvalidFileException):
        return False


def _hide_peer_session_names(state):
    def hide(row):
        if not isinstance(row, dict):
            return
        provider = row.get("provider")
        names = {"claude": "Claude session", "codex": "Codex session",
                 "hermes": "Hermes session", "opencode": "OpenCode session"}
        row["displayName"] = names.get(provider, "Session") if isinstance(provider, str) else "Session"
        row.pop("displayNameSource", None)
        scope = row.pop("hermesConversation", None)
        if provider == "hermes" and isinstance(scope, dict) and _valid_hermes_scope(scope):
            profile_id = scope["profileID"]
            ordinal = scope.get("ordinal")
            safe = {"profileID": profile_id, "profileLabel": "Hermes profile #" + profile_id[-8:], "kind": scope["kind"]}
            if type(ordinal) is int and ordinal > 0:
                safe["ordinal"] = ordinal
            row["hermesConversation"] = safe
            row["displayName"] = _hermes_alias(safe)
        for child in row.get("children") or []:
            hide(child)
    for row in state.get("sessions", []):
        hide(row)


# Per-process salt for served background-task ids, like the Swift peer
# projection's: stable while this server runs, so a Blob World robot keeps its
# body between polls, and never derivable back to the raw task id.
_TASK_ID_SALT = secrets.token_hex(16)
MAX_SERVED_BACKGROUND_TASKS = 64
_SERVED_TASK_KINDS = {"shell": "Background shell", "monitor": "Monitor"}
_SERVED_TASK_PROCESS_STATES = ("running", "exited", "unobserved")


def _served_task_id(raw_id):
    digest = hashlib.sha256((_TASK_ID_SALT + raw_id).encode("utf-8", "surrogatepass")).hexdigest()
    return "work-" + digest[:32]


def _project_served_background_task(task):
    """One background task as NetworkStateProjection sends it, or None.

    A current app already writes tasks in this shape, but an older app's
    export and an older peer's service still carry the raw task id and the
    process PID. Every route here can reach an allowed remote client,
    so only the kind, a fixed label, the process state and the meter readings
    leave this process.
    """
    if not isinstance(task, dict):
        return None
    kind, process, raw_id = task.get("kind"), task.get("process"), task.get("id")
    if kind not in _SERVED_TASK_KINDS or process not in _SERVED_TASK_PROCESS_STATES:
        return None
    if not isinstance(raw_id, str) or len(raw_id.encode("utf-8", "surrogatepass")) > MAX_PEER_STRING_BYTES:
        return None
    item = {"id": _served_task_id(raw_id), "kind": kind, "label": _SERVED_TASK_KINDS[kind], "process": process}
    cpu = task.get("cpuPercent")
    if isinstance(cpu, (int, float)) and not isinstance(cpu, bool) and math.isfinite(cpu) and 0 <= cpu <= 100_000:
        item["cpuPercent"] = cpu
    memory = task.get("memoryBytes")
    if type(memory) is int and 0 <= memory <= 1_000_000_000_000:
        item["memoryBytes"] = memory
    return item


def _project_served_telemetry(state):
    """Strip process identity from every row a state route serves.

    Applies to the local export and to a fetched peer document alike: session
    and child PIDs are dropped, and background tasks are reduced to the Swift
    peer projection's shape (salted id, fixed label, no PID, no start time,
    at most 64). Other machines' reader status (`unreadProviders`) is only
    read by the native app, which validates it; no route here passes it on.
    Returns True when anything changed.
    """
    changed = False
    if isinstance(state, dict) and "unreadProviders" in state:
        del state["unreadProviders"]
        changed = True

    def project(row, depth=0):
        nonlocal changed
        if not isinstance(row, dict) or depth > MAX_PEER_NESTING_DEPTH:
            return
        if "pid" in row:
            del row["pid"]
            changed = True
        if "backgroundTasks" in row:
            raw = row["backgroundTasks"]
            tasks = raw[:MAX_SERVED_BACKGROUND_TASKS] if isinstance(raw, list) else []
            row["backgroundTasks"] = [item for item in map(_project_served_background_task, tasks) if item is not None]
            changed = True
        children = row.get("children")
        if isinstance(children, list):
            for child in children:
                project(child, depth + 1)

    sessions = state.get("sessions") if isinstance(state, dict) else None
    if isinstance(sessions, list):
        for row in sessions:
            project(row)
    return changed


def _read_local_state(path=None, *, with_local_titles=False):
    """Read one local export generation without unbounded allocation.

    The result is what a remote client may see: process identity is projected
    away (see `_project_served_telemetry`) after the title companion is matched
    against the exact bytes on disk.
    """
    source = Path(STATE_PATH if path is None else path)
    size = source.stat().st_size
    if size > MAX_PEER_STATE_BYTES:
        raise ValueError("local state too large")
    with source.open("rb") as handle:
        data = handle.read(MAX_PEER_STATE_BYTES + 1)
    if len(data) > MAX_PEER_STATE_BYTES:
        raise ValueError("local state too large")
    decoded = json.loads(data)
    clamped, changed = _clamp_local_state(decoded)
    changed = _clamp_local_sessions(clamped) or changed
    if with_local_titles:
        _with_t3_titles(source, data, _validate_peer_state(clamped))
    changed = _project_served_telemetry(clamped) or changed
    if changed:
        data = json.dumps(clamped, separators=(",", ":")).encode("utf-8")
    return data, _validate_peer_state(clamped)


def _read_usage_state(path=None):
    """Read the app-written usage summary under its OWN byte bound.

    The bound is enforced with `stat()` BEFORE the body is opened, so an
    over-bound file is refused without ever being pulled into memory — exactly
    the shape of `_read_local_state`'s own bound, but against the usage route's
    separate limit. Returns `(raw_bytes, decoded_object)`; the RAW bytes are
    what the browser receives, so the app keeps ownership of the encoding.
    """
    source = Path(USAGE_STATE_PATH if path is None else path)
    size = source.stat().st_size
    if size > MAX_USAGE_STATE_BYTES:
        raise ValueError("usage summary too large")
    with source.open("rb") as handle:
        data = handle.read(MAX_USAGE_STATE_BYTES + 1)
    if len(data) > MAX_USAGE_STATE_BYTES:
        raise ValueError("usage summary too large")
    decoded = json.loads(data)
    if not isinstance(decoded, dict):
        raise ValueError("usage summary must be an object")
    return data, decoded


def _read_usage_history(path=None):
    """Read the app-written usage history under its OWN byte bound.

    Same shape as `_read_usage_state`: `stat()` refuses an over-bound file
    before a byte is read, the read itself is capped at the bound, and the
    document must be a JSON object that names this generator and schema — a
    different file dropped at the path is refused, not forwarded. Returns
    `(raw_bytes, decoded_object)`; the browser receives the app's raw bytes.
    """
    source = Path(USAGE_HISTORY_PATH if path is None else path)
    size = source.stat().st_size
    if size > MAX_USAGE_HISTORY_BYTES:
        raise ValueError("usage history too large")
    with source.open("rb") as handle:
        data = handle.read(MAX_USAGE_HISTORY_BYTES + 1)
    if len(data) > MAX_USAGE_HISTORY_BYTES:
        raise ValueError("usage history too large")
    decoded = json.loads(data)
    if not isinstance(decoded, dict):
        raise ValueError("usage history must be an object")
    if decoded.get("generator") != USAGE_HISTORY_GENERATOR or decoded.get("schemaVersion") != 1:
        raise ValueError("usage history schema mismatch")
    if not isinstance(decoded.get("days"), list) or not isinstance(decoded.get("dimensions"), dict):
        raise ValueError("usage history malformed")
    # An explicit publisher failure marks retained history stale whether or not
    # a ledger sits beside it; a missing or unreadable status stays compatible.
    failing = False
    status_path = Path(str(source) + ".status")
    try:
        fd = os.open(status_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as status_file:
            info = os.fstat(status_file.fileno())
            if stat.S_ISREG(info.st_mode) and info.st_size <= 4096:
                status_data = status_file.read(4097)
                if len(status_data) <= 4096:
                    failing = json.loads(status_data).get("failing") is True
    except (OSError, ValueError, AttributeError):
        pass
    ledger = source.with_name("usage-ledger.db")
    if failing and not ledger.exists():
        decoded["freshness"] = "stale"
        data = json.dumps(decoded, separators=(",", ":")).encode("utf-8")
    if ledger.exists():
        def current_stamp(path):
            stat = path.stat()
            return stat.st_ino, stat.st_size, stat.st_mtime_ns
        def recorded_stamp(text):
            inode, size, modified = text.split(":")
            return int(inode), int(size), int(modified)
        try:
            base, wal = decoded.get("ledgerStamp", "").split("|")
            wal_path = Path(str(ledger) + "-wal")
            current = recorded_stamp(base) == current_stamp(ledger) and (
                recorded_stamp(wal) == current_stamp(wal_path) if wal_path.exists() else wal == "none")
        except (ValueError, OSError, TypeError):
            current = False
        within_cadence = False
        try:
            generated = datetime.fromisoformat(decoded["generatedAt"].replace("Z", "+00:00")).timestamp()
            within_cadence = 0 <= time.time() - generated <= 90  # shared cadence 60 + grace 30
        except (KeyError, ValueError, TypeError):
            pass
        if failing or (not current and not (decoded.get("ledgerStamp") and within_cadence)):
            decoded["freshness"] = "stale"
            data = json.dumps(decoded, separators=(",", ":")).encode("utf-8")
    return data, decoded


# ---------------------------------------------------------------------------

def _normalized_peer_state_url(raw: str, default_port: int = 8077):
    """Mirror the app's fail-closed peer-address rules for dashboard aggregation."""
    text = raw.strip()
    if not text or any(ch.isspace() for ch in text):
        return None
    lowered = text.lower()
    if "://" in lowered and not lowered.startswith("http://"):
        return None
    candidate = text if lowered.startswith("http://") else f"http://{text}"
    try:
        parsed = urlsplit(candidate)
        port = parsed.port or default_port
    except ValueError:
        return None
    if parsed.scheme.lower() != "http" or parsed.username is not None or parsed.password is not None:
        return None
    if parsed.query or parsed.fragment or parsed.path not in ("", "/"):
        return None
    host = parsed.hostname
    if not host or not _allowed_peer_host(host) or not (0 < port <= 65535):
        return None
    netloc = f"[{host}]:{port}" if ":" in host else f"{host}:{port}"
    return urlunsplit(("http", netloc, "/api/state", "", ""))


# The peer's own Visualizer listener is tried first, the legacy dashboard
# service second (s113) — mirrors the app's PeerRules.portCandidates so both
# consumers find a peer running either.
PEER_PORT_CANDIDATES = (8078, 8077)
PEER_FAILURE_BACKOFF_SECONDS = 15.0


def _peer_state_url_candidates(raw: str):
    """Preferred-order state URLs for one peer address.

    An address typed with an explicit port yields that single URL; a bare
    address yields the app listener first, then the legacy dashboard. Empty
    when the address is invalid.
    """
    urls = []
    for port in PEER_PORT_CANDIDATES:
        url = _normalized_peer_state_url(raw, default_port=port)
        if url is None:
            return []
        if url not in urls:
            urls.append(url)
    return urls


class PeerFetchMemo:
    """Sticky port choice plus a short failure backoff.

    The peer fetch runs synchronously inside the request handler, so without
    this every dashboard poll against a dead peer blocks for the full connect
    timeout — the page visibly hangs. After a failure the peer is reported
    unreachable for a few seconds without a new fetch, and the next real
    attempt tries the other port candidate.
    """

    def __init__(self):
        self._lock = threading.Lock()
        self._port_index = 0
        self._failed_at = None

    def next_url(self, candidates, now):
        with self._lock:
            if (
                self._failed_at is not None
                and (now - self._failed_at) < PEER_FAILURE_BACKOFF_SECONDS
            ):
                return None
            return candidates[self._port_index % len(candidates)]

    def succeeded(self):
        with self._lock:
            self._failed_at = None

    def failed(self, now):
        with self._lock:
            self._failed_at = now
            self._port_index += 1


_PEER_FETCH_MEMO = PeerFetchMemo()


def _read_peer_preferences(path=PREFERENCES_PATH):
    """Read only the two allowlisted peer keys from the app's preferences."""
    try:
        with Path(path).open("rb") as handle:
            values = plistlib.load(handle)
    except (FileNotFoundError, OSError, plistlib.InvalidFileException):
        return {"enabled": False, "address": ""}
    enabled = values.get("peerStateEnabled") is True
    address = values.get("peerStateAddress")
    if not isinstance(address, str):
        address = ""
    return {"enabled": enabled, "address": address[:512]}


class SnapshotFreshness:
    """Classify a machine by whether its exported marker advances on our clock."""

    def __init__(self, stale_after=PEER_SNAPSHOT_STALE_AFTER, monotonic=time.monotonic):
        self._stale_after = stale_after
        self._monotonic = monotonic
        self._lock = threading.Lock()
        self._observations = {}

    def observe(self, key, state):
        marker = state.get("generatedAt") or state.get("updatedAt")
        if not isinstance(marker, str) or not marker.strip():
            return "stale"
        now = self._monotonic()
        with self._lock:
            previous = self._observations.get(key)
            if previous is None or previous[0] != marker:
                self._observations[key] = (marker, now)
                return "live"
            return "live" if now - previous[1] <= self._stale_after else "stale"


_LOCAL_SNAPSHOT_FRESHNESS = SnapshotFreshness()
_PEER_SNAPSHOT_FRESHNESS = SnapshotFreshness()


def _connect_peer_socket(host: str, port: int, timeout: float):
    address = ipaddress.ip_address(host)
    family = socket.AF_INET6 if address.version == 6 else socket.AF_INET
    target = (str(address), port, 0, 0) if address.version == 6 else (str(address), port)
    peer_socket = socket.socket(family, socket.SOCK_STREAM)
    peer_socket.settimeout(timeout)
    try:
        peer_socket.connect(target)
    except BaseException:
        peer_socket.close()
        raise
    return peer_socket


def _peer_response_layout(data):
    marker = data.find(b"\r\n\r\n")
    if marker < 0:
        if len(data) > MAX_PEER_HEADER_BYTES:
            raise ValueError("peer headers too large")
        return None
    if marker > MAX_PEER_HEADER_BYTES:
        raise ValueError("peer headers too large")
    lines = data[:marker].split(b"\r\n")
    if not lines or len(lines[0].split()) < 2 or lines[0].split()[1] != b"200":
        raise ValueError("peer state unavailable")
    headers = {}
    for line in lines[1:]:
        if b":" not in line:
            raise ValueError("malformed peer headers")
        name, value = line.split(b":", 1)
        headers[bytes(name.strip().lower())] = bytes(value.strip())
    if b"transfer-encoding" in headers:
        raise ValueError("peer transfer encoding unsupported")
    try:
        content_length = int(headers[b"content-length"])
    except (KeyError, TypeError, ValueError):
        raise ValueError("peer content length required")
    if not 0 <= content_length <= MAX_PEER_STATE_BYTES:
        raise ValueError("peer state too large")
    body_start = marker + 4
    return body_start, body_start + content_length


def _fetch_peer_state(
    url: str,
    *,
    monotonic=time.monotonic,
    socket_factory=None,
):
    parsed = urlsplit(url)
    host = parsed.hostname
    port = parsed.port
    if (
        parsed.scheme != "http"
        or parsed.username is not None
        or parsed.password is not None
        or parsed.path != "/api/state"
        or parsed.query
        or parsed.fragment
        or host is None
        or port is None
        or not _allowed_peer_host(host)
    ):
        raise ValueError("invalid peer state URL")

    deadline = monotonic() + PEER_FETCH_TIMEOUT
    connector = socket_factory or _connect_peer_socket
    remaining = deadline - monotonic()
    if remaining <= 0:
        raise TimeoutError("peer fetch deadline exceeded")
    peer_socket = connector(host, port, remaining)
    try:
        host_header = f"[{host}]:{port}" if ":" in host else f"{host}:{port}"
        request = (
            f"GET /api/state HTTP/1.1\r\nHost: {host_header}\r\n"
            "Accept: application/json\r\nConnection: close\r\n\r\n"
        ).encode("ascii")
        remaining = deadline - monotonic()
        if remaining <= 0:
            raise TimeoutError("peer fetch deadline exceeded")
        peer_socket.settimeout(remaining)
        peer_socket.sendall(request)

        response = bytearray()
        layout = None
        while layout is None or len(response) < layout[1]:
            remaining = deadline - monotonic()
            if remaining <= 0:
                raise TimeoutError("peer fetch deadline exceeded")
            peer_socket.settimeout(remaining)
            chunk = peer_socket.recv(64 * 1024)
            if not chunk:
                break
            response.extend(chunk)
            if len(response) > MAX_PEER_HEADER_BYTES + MAX_PEER_STATE_BYTES:
                raise ValueError("peer response too large")
            layout = _peer_response_layout(response)
    finally:
        peer_socket.close()

    layout = _peer_response_layout(response)
    if layout is None or len(response) < layout[1]:
        raise ValueError("incomplete peer response")
    body_start, body_end = layout
    decoded = json.loads(bytes(response[body_start:body_end]))
    return _validate_peer_state(decoded)


def _machine_name(state, fallback):
    value = state.get("machineName") if isinstance(state, dict) else None
    if not isinstance(value, str) or not value.strip():
        value = fallback
    return value.strip()[:64]


# #220 (the #138 naming rule, as `PeerState.reportedMachineLabel`): a Mac peer
# always sends the fixed wire name "Other Mac", which is never shown; only a
# Linux collector (`platform: "linux"`) reports its own hostname. Anything else
# is the neutral "Other machine".
PEER_FALLBACK_NAME = "Other machine"
PEER_PLACEHOLDER_NAMES = frozenset({"Other Mac", "This Mac", "Other machine", "Other machines"})
PEER_NAME_MAX_LENGTH = 32


def _peer_machine_name(state):
    """The name the dashboard shows for the peer: a Linux peer's hostname, else "Other machine"."""
    if not isinstance(state, dict) or state.get("platform") != "linux":
        return PEER_FALLBACK_NAME
    value = state.get("machineName")
    if not isinstance(value, str):
        return PEER_FALLBACK_NAME
    name = value.strip()
    # Fail closed: a control character or a path is never a machine name.
    if not name or any(unicodedata.category(ch) == "Cc" for ch in name) or "/" in name:
        return PEER_FALLBACK_NAME
    name = name[:PEER_NAME_MAX_LENGTH]
    return PEER_FALLBACK_NAME if name in PEER_PLACEHOLDER_NAMES else name


def build_dashboard_payload(
    local_state,
    peer_preferences=None,
    fetcher=_fetch_peer_state,
    freshness_tracker=_PEER_SNAPSHOT_FRESHNESS,
    local_freshness_tracker=_LOCAL_SNAPSHOT_FRESHNESS,
    fetch_memo=None,
    monotonic=time.monotonic,
):
    """Return local + peer states as separate, independently fresh machine lanes."""
    _validate_peer_state(local_state)
    preferences = peer_preferences or {"enabled": False, "address": ""}
    local_status = local_freshness_tracker.observe("local", local_state)
    machines = []
    if local_status == "live":
        machines.append({
            "origin": "local",
            "name": _machine_name(local_state, "This Mac"),
            "status": "live",
            "state": local_state,
        })
    peer = {"enabled": preferences.get("enabled") is True, "status": "off"}
    raw_address = preferences.get("address")
    address = raw_address if isinstance(raw_address, str) else ""
    if peer["enabled"]:
        memo = fetch_memo if fetch_memo is not None else _PEER_FETCH_MEMO
        candidates = _peer_state_url_candidates(address)
        if not candidates:
            peer["status"] = "invalid"
        else:
            # Freshness is keyed by the ADDRESS, not the fetched URL: a port
            # switch between the app listener and the legacy service must not
            # reset advance detection for what is the same machine.
            url = memo.next_url(candidates, monotonic())
            if url is None:
                # Recent failure — report unreachable immediately instead of
                # blocking this request on another doomed connect timeout.
                peer["status"] = "unreachable"
            else:
                try:
                    remote_state = fetcher(url)
                    if not isinstance(remote_state, dict):
                        raise ValueError("peer state must be an object")
                    _validate_peer_state(remote_state)
                    # An older peer's Python service may still send raw task
                    # ids and PIDs; this dashboard never passes them on.
                    _project_served_telemetry(remote_state)
                    memo.succeeded()
                    peer["status"] = freshness_tracker.observe(address, remote_state)
                    if peer["status"] == "live":
                        machines.append({
                            "origin": "peer",
                            "name": _peer_machine_name(remote_state),
                            "status": "live",
                            "state": remote_state,
                        })
                except Exception:
                    # Keep the local dashboard useful without exposing transport
                    # internals or configured addresses to the browser payload.
                    memo.failed(monotonic())
                    peer["status"] = "unreachable"
    return {
        "generatedAt": local_state.get("generatedAt") or local_state.get("updatedAt"),
        "machines": machines,
        "local": {"status": local_status},
        "peer": peer,
    }


def _peer_is_allowed(peer_ip: str) -> bool:
    """Return True iff peer_ip is loopback or inside a Tailscale range.

    Handles IPv4-mapped IPv6 (`::ffff:127.0.0.1`) by extracting the IPv4
    address before matching against IPv4 networks. Any parse failure is
    treated as "not allowed" — fail closed.
    """
    try:
        addr = ipaddress.ip_address(peer_ip)
    except ValueError:
        return False
    if isinstance(addr, ipaddress.IPv6Address) and addr.ipv4_mapped is not None:
        addr = addr.ipv4_mapped
    return any(addr in net for net in _ALLOWED_NETWORKS)


def _allowed_request_host(value: str, server_port: int) -> bool:
    """Reject browser DNS-rebinding Host values at the HTTP boundary."""
    if not isinstance(value, str) or not value or any(ch.isspace() for ch in value):
        return False
    try:
        parsed = urlsplit(f"//{value}")
        host = parsed.hostname
        port = parsed.port
    except ValueError:
        return False
    if (
        host is None
        or parsed.username is not None
        or parsed.password is not None
        or parsed.path not in ("", "/")
        or parsed.query
        or parsed.fragment
        or port != server_port
    ):
        return False
    if host.lower() == "localhost":
        return True
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return False
    if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped is not None:
        address = address.ipv4_mapped
    return any(address in network for network in _ALLOWED_NETWORKS)


# ---------------------------------------------------------------------------
# Blob World embed helpers (Route A)
# ---------------------------------------------------------------------------
# The dashboard serves the SAME BlobWorldWeb assets the visualizer app bundles
# (repo canonical: <repo>/visualizer/visualizer/BlobWorldWeb) so the real
# animated scene can be reached from :8077 over Tailscale. The web root is
# resolved read-only at request time:
#   1. the module-level BLOB_WORLD_WEB_ROOT override (deployment / tests)
#   2. VISUALIZER_BLOB_WORLD_DIR env override (tests / explicit ops)
#   3. a BlobWorldWeb folder beside server.py (deployed ~/Tools copy layout)
#   4. the in-repo canonical path (dev/test layout)
# When none of them carries an index.html the routes answer 404 — an override
# that lacks the scene entry point falls through instead of failing the request
# — and the dashboard UI reports the scene is unavailable instead of breaking.


def _blob_world_root_candidates():
    if BLOB_WORLD_WEB_ROOT is not None:
        yield Path(BLOB_WORLD_WEB_ROOT).expanduser()
    explicit = os.environ.get("VISUALIZER_BLOB_WORLD_DIR", "").strip()
    if explicit:
        yield Path(explicit).expanduser()
    here = Path(__file__).resolve().parent
    yield here / "BlobWorldWeb"
    yield here.parent / "visualizer" / "visualizer" / "BlobWorldWeb"


def blob_world_web_root():
    """First candidate that actually carries the scene entry point, else None."""
    for candidate in _blob_world_root_candidates():
        if (candidate / "index.html").is_file():
            return candidate
    return None


PWA_FILES = {
    "/pwa/manifest.webmanifest": ("manifest.webmanifest", "application/manifest+json"),
    "/pwa/icon-180.png": ("icon-180.png", "image/png"),
    "/pwa/icon-192.png": ("icon-192.png", "image/png"),
    "/pwa/icon-512.png": ("icon-512.png", "image/png"),
}


def pwa_payload(request_path):
    """Fixed home-screen install files beside index.html, or None."""
    entry = PWA_FILES.get(request_path)
    if entry is None:
        return None
    path = Path(__file__).resolve().parent / "pwa" / entry[0]
    try:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 1024 * 1024:
            return None
        return path.read_bytes(), entry[1]
    except OSError:
        return None


def blob_world_static_payload(raw_path):
    """Resolve one /blobworld request to (content_type, body) or a status int.

    Mirrors BlobWorldHTTPServer.staticFileResponse: query strings are ignored
    (the scene cache-busters its module URLs with ?v=...), path traversal and
    symlink escapes are refused by resolving symlinks and re-checking the web
    root boundary, directory listings are never served, and files are capped at
    the same 8 MiB limit the embedded server uses. Returns (bytes, content_type)
    on success or an HTTP status code (404/403/413) on failure.
    """
    root = blob_world_web_root()
    if root is None:
        return 404
    request_path = urlsplit(raw_path).path
    if request_path == BLOB_WORLD_ROUTE:
        rel = "index.html"
    elif request_path.startswith(BLOB_WORLD_ROUTE + "/"):
        rel = request_path[len(BLOB_WORLD_ROUTE) + 1:]
        if rel == "":
            rel = "index.html"
    else:
        return 404

    if ".." in Path(rel).parts:
        return 403
    # A NUL byte is not a path byte. `resolve()` raises `ValueError` for one, and
    # an uncaught raise here kills the handler before a status line is written
    # (an empty reply plus a traceback on stderr). It is a malformed request, so
    # it is refused with a bounded status like every other refusal on this route.
    if "\x00" in rel:
        return 400
    try:
        candidate = (root / rel).resolve()
        resolved_root = root.resolve()
    except (ValueError, OSError):
        # An unresolvable path is refused, never probed further and never
        # reported as a missing file.
        return 403
    try:
        candidate.relative_to(resolved_root)
    except ValueError:
        return 403
    if not candidate.is_file():
        return 404
    try:
        size = candidate.stat().st_size
    except OSError:
        return 404
    if size > BLOB_WORLD_MAX_FILE_BYTES:
        return 413
    try:
        data = candidate.read_bytes()
    except OSError:
        return 404
    if len(data) > BLOB_WORLD_MAX_FILE_BYTES:
        return 413
    return data, _blob_world_content_type(candidate.name)


def _blob_world_content_type(filename: str) -> str:
    """Map an extension to a Content-Type from an explicit allowlist only."""
    lowered = filename.lower()
    if lowered.endswith(".html"):
        return "text/html; charset=utf-8"
    if lowered.endswith(".js"):
        return "application/javascript; charset=utf-8"
    if lowered.endswith(".css"):
        return "text/css; charset=utf-8"
    if lowered.endswith(".json"):
        return "application/json; charset=utf-8"
    if lowered.endswith(".png"):
        return "image/png"
    if lowered.endswith(".svg"):
        return "image/svg+xml"
    if lowered.endswith(".ttf"):
        return "font/ttf"
    if lowered.endswith(".woff2"):
        return "font/woff2"
    if lowered.endswith(".txt") or lowered.endswith(".md"):
        return "text/plain; charset=utf-8"
    return "application/octet-stream"


def _blob_world_state_bytes(local_state):
    """Augment the local export into the BlobWorld /state contract (no peers).

    BlobWorldHTTPServer splices in `stale` and `schemaTooNew` before the scene
    reads it. Peer rows are deliberately ABSENT here: the dashboard only ever
    serves the on-disk local state, so peer data can never echo back through a
    second Mac's dashboard poll (the A<->B loop stays impossible).
    """
    augmented = dict(local_state)
    schema_version = augmented.get("schemaVersion")
    augmented["schemaTooNew"] = schema_version not in (None, 1)
    augmented["stale"] = _blob_state_is_stale(augmented.get("generatedAt"))
    return json.dumps(augmented, separators=(",", ":")).encode("utf-8")


def _blob_state_is_stale(marker):
    """Mirror the app's exported-marker staleness rule (>30s since generatedAt)."""
    if not isinstance(marker, str) or not marker.strip():
        return True
    parsed = _parse_iso8601(marker)
    if parsed is None:
        return True
    return (time.time() - parsed) > 30.0


def _parse_iso8601(value):
    """Parse ISO-8601 with or without fractional seconds; returns epoch or None."""
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        return datetime.fromisoformat(text).timestamp()
    except ValueError:
        # Fall back to a second-resolution parse (no fractional seconds).
        try:
            return datetime.strptime(text, "%Y-%m-%dT%H:%M:%S%z").timestamp()
        except ValueError:
            return None


# The refusal page is pinned here instead of taken from http.server (#164).
# Python's own page differs by version: 3.11 switched to an HTML5 template and
# renders the status in "%(code)s" as "501" instead of
# "HTTPStatus.NOT_IMPLEMENTED"; 3.13 renamed the 413/414 phrases; 3.14 added a
# color-scheme style. The same refusal then had another body and
# Content-Length on every host Python. This is the 3.9 template that macOS's
# /usr/bin/python3 serves, with the status rendered as a plain number.
DASHBOARD_ERROR_PAGE = """\
<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01//EN"
        "http://www.w3.org/TR/html4/strict.dtd">
<html>
    <head>
        <meta http-equiv="Content-Type" content="text/html;charset=utf-8">
        <title>Error response</title>
    </head>
    <body>
        <h1>Error response</h1>
        <p>Error code: %(code)d</p>
        <p>Message: %(message)s.</p>
        <p>Error code explanation: %(code)s - %(explain)s.</p>
    </body>
</html>
"""

DASHBOARD_ERROR_CONTENT_TYPE = "text/html;charset=utf-8"

# Phrase and explanation (Python 3.9 table) for every status this handler or
# http.server's request parser can refuse with.
DASHBOARD_ERROR_TEXTS = {
    400: ("Bad Request", "Bad request syntax or unsupported method"),
    403: ("Forbidden", "Request forbidden -- authorization will not help"),
    404: ("Not Found", "Nothing matches the given URI"),
    413: ("Request Entity Too Large", "Entity is too large"),
    414: ("Request-URI Too Long", "URI is too long"),
    431: ("Request Header Fields Too Large",
          "The server is unwilling to process the request because its header fields are too large"),
    501: ("Not Implemented", "Server does not support this operation"),
    505: ("HTTP Version Not Supported", "Cannot fulfill request"),
}


class DashboardHandler(SimpleHTTPRequestHandler):
    timeout = 30  # kill stalled clients so one slow socket cannot pin a worker
    error_message_format = DASHBOARD_ERROR_PAGE
    error_content_type = DASHBOARD_ERROR_CONTENT_TYPE

    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(DASHBOARD_DIR), **kwargs)

    def send_error(self, code, message=None, explain=None):
        # A plain int, so "%(code)s" never renders an HTTPStatus name, and the
        # pinned texts, so the page does not follow the host Python's table.
        code = int(code)
        phrase, explanation = DASHBOARD_ERROR_TEXTS.get(code, (None, None))
        super().send_error(code,
                           phrase if message is None else message,
                           explanation if explain is None else explain)

    def parse_request(self):
        # Gate every request — GET, HEAD, anything — on the peer-IP allowlist
        # before any do_* dispatch can read state.json or the dashboard files.
        # Returning False short-circuits handle_one_request so no do_* runs.
        if not super().parse_request():
            return False
        # More than one Host, or the request is malformed (RFC 7230 §5.4).
        # Reading only the first value would let a raw client send
        # `Host: 127.0.0.1:<port>` plus `Host: evil.example.com` and be judged on
        # whichever came first — the embedded Blob World server refuses this at
        # its own request boundary, and the two lanes must agree.
        if len(self.headers.get_all("Host") or []) > 1:
            self.send_error(400, "Bad Request")
            try:
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            self.close_connection = True
            return False
        peer_ip = self.client_address[0] if self.client_address else ""
        host_header = self.headers.get("Host", "")
        if not _peer_is_allowed(peer_ip) or not _allowed_request_host(
            host_header,
            int(getattr(self.server, "server_port", 0)),
        ):
            # Reject both non-tailnet clients and DNS-rebinding Host values before
            # any endpoint can expose telemetry.
            self.send_error(403, "Forbidden")
            try:
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            self.close_connection = True
            return False
        return True

    def do_GET(self):
        # Route order is shared with do_HEAD below; keep it in sync with
        # this list. Everything not named here stays 404.
        if self.path == "/api/state":
            self.send_state()
        elif self.path == "/api/dashboard-state":
            self.send_dashboard_state()
        elif self.path == "/api/usage":
            self.send_usage_state()
        elif self.path == "/api/usage-history":
            self.send_usage_history()
        elif self.path == "/state":
            # BlobWorld-compatible local feed for the embedded scene.
            self.send_blob_state()
        elif self.path == BLOB_WORLD_ROUTE or self.path.startswith(BLOB_WORLD_ROUTE + "/"):
            self.send_blob_world_file()
        elif self.path in PWA_FILES:
            self.send_pwa_file()
        elif self.path == "/" or self.path == "/index.html":
            self.path = "/index.html"
            super().do_GET()
        else:
            # The dashboard is a single self-contained HTML file. Do not expose
            # server.py, directory listings, or symlinks placed beside it.
            self.send_error(404, "Not Found")

    def do_HEAD(self):
        if self.path == "/api/state":
            # Documented contract: GET and HEAD share the same confined route
            # list. HEAD answers reachability probes headers-only.
            self.send_state(head_only=True)
        elif self.path == "/api/usage":
            self.send_usage_state(head_only=True)
        elif self.path == "/api/usage-history":
            self.send_usage_history(head_only=True)
        elif self.path == "/state":
            self.send_blob_state(head_only=True)
        elif self.path == BLOB_WORLD_ROUTE or self.path.startswith(BLOB_WORLD_ROUTE + "/"):
            self.send_blob_world_file(head_only=True)
        elif self.path in PWA_FILES:
            self.send_pwa_file(head_only=True)
        elif self.path == "/" or self.path == "/index.html":
            self.path = "/index.html"
            super().do_HEAD()
        else:
            self.send_error(404, "Not Found")

    def send_state(self, head_only=False):
        try:
            sharing = _peer_share_session_names()
            data, state = _read_local_state(with_local_titles=sharing)
            if not sharing:
                _hide_peer_session_names(state)
            if state.get("sessions"):
                data = json.dumps(state, separators=(",", ":")).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            if not head_only:
                self.write(data)
        except FileNotFoundError:
            self.send_response(404)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if not head_only:
                self.write(json.dumps({"error": "state.json not found"}).encode())
        except (json.JSONDecodeError, ValueError, TypeError, OSError):
            self.send_response(503)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if not head_only:
                self.write(json.dumps({"error": "state unavailable"}).encode())

    def send_dashboard_state(self):
        try:
            sharing = _peer_share_session_names()
            _, local_state = _read_local_state(with_local_titles=sharing)
            if not sharing:
                _hide_peer_session_names(local_state)
            payload = build_dashboard_payload(local_state, _read_peer_preferences())
            data = json.dumps(payload, separators=(",", ":")).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.write(data)
        except FileNotFoundError:
            self.send_response(404)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.write(json.dumps({"error": "state.json not found"}).encode())
        except (json.JSONDecodeError, ValueError, TypeError, OSError):
            self.send_response(503)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.write(json.dumps({"error": "state unavailable"}).encode())

    def send_usage_state(self, head_only=False):
        """Serve the app-written usage summary from its own file and bound.

        Same status shape as send_state: 200 for a readable, in-bound JSON
        object; 404 when the app has not written one yet; 503 when the file is
        present but malformed, over MAX_USAGE_STATE_BYTES, or unreadable. No
        error body ever echoes a filesystem path.
        """
        try:
            data, _ = _read_usage_state()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            if not head_only:
                self.write(data)
        except FileNotFoundError:
            self.send_response(404)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if not head_only:
                self.write(json.dumps({"error": "usage summary not found"}).encode())
        except (json.JSONDecodeError, ValueError, TypeError, OSError):
            self.send_response(503)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if not head_only:
                self.write(json.dumps({"error": "usage summary unavailable"}).encode())

    def send_usage_history(self, head_only=False):
        """Serve the app-written usage history from its own file and bound.

        200 for a readable, in-bound history document; 404 when the app has not
        written one yet; 503 when it is present but malformed, the wrong
        document, over MAX_USAGE_HISTORY_BYTES, or unreadable. No error body
        ever echoes a filesystem path.
        """
        try:
            data, _ = _read_usage_history()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            if not head_only:
                self.write(data)
        except FileNotFoundError:
            self.send_response(404)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if not head_only:
                self.write(json.dumps({"error": "usage history not found"}).encode())
        except (json.JSONDecodeError, ValueError, TypeError, OSError):
            self.send_response(503)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if not head_only:
                self.write(json.dumps({"error": "usage history unavailable"}).encode())




    def send_blob_state(self, head_only=False):
        """Serve the BlobWorld /state contract from the LOCAL export only."""
        try:
            sharing = _peer_share_session_names()
            _, local_state = _read_local_state(with_local_titles=sharing)
            if not sharing:
                _hide_peer_session_names(local_state)
            data = _blob_world_state_bytes(local_state)
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            if not head_only:
                self.write(data)
        except FileNotFoundError:
            self.send_response(404)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if not head_only:
                self.write(json.dumps({"error": "state.json not found"}).encode())
        except (json.JSONDecodeError, ValueError, TypeError, OSError):
            self.send_response(503)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if not head_only:
                self.write(json.dumps({"error": "state unavailable"}).encode())

    def send_blob_world_file(self, head_only=False):
        """Serve one read-only BlobWorldWeb asset with strict confinement."""
        payload = blob_world_static_payload(self.path)
        if isinstance(payload, int):
            reason = {400: "Bad Request", 403: "Forbidden", 404: "Not Found", 413: "Payload Too Large"}.get(
                payload, "Not Found"
            )
            self.send_error(payload, reason)
            return
        data, content_type = payload
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if not head_only:
            self.write(data)

    def send_pwa_file(self, head_only=False):
        payload = pwa_payload(self.path)
        if payload is None:
            self.send_error(404, "Not Found")
            return
        data, content_type = payload
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "max-age=3600")
        self.end_headers()
        if not head_only:
            self.write(data)

    def write(self, data):
        try:
            self.wfile.write(data)
        except BrokenPipeError:
            pass

    def log_message(self, format, *args):
        # Suppress the spammy `/api/state`, `/api/usage` access-log
        # lines (polled every few seconds by the dashboard UI) and the Blob World
        # scene's `/state` poll (every 1.5s while the embed is open) plus its
        # static asset requests. Other call paths into log_message may pass
        # non-string args — notably `send_error` -> `log_error` calls
        # `log_message("code %d, message %s", code, message)` where args[0] is
        # an int. Treat anything non-stringy as "not a request line" and let it
        # through to the default logger.
        first = args[0] if args else ""
        if isinstance(first, str) and (
            "/api/state" in first
            or "/api/usage" in first
            or "/state " in first
            or "/blobworld" in first
        ):
            return
        super().log_message(format, *args)


def start_ppid_watchdog():
    # Exit if the external process that launched this server dies. The Services
    # app currently owns that lifecycle; visualizer itself never spawns this
    # process. Reparenting changes getppid(), which covers abrupt owner death
    # without depending on an app-side signal trap.
    initial_ppid = os.getppid()
    if initial_ppid == 1:
        return  # Already orphaned at launch (or launched directly under launchd)

    def watch():
        while True:
            time.sleep(2)
            if os.getppid() != initial_ppid:
                os._exit(0)

    t = threading.Thread(target=watch, daemon=True)
    t.start()


def main():
    parser = argparse.ArgumentParser(description="visualizer dashboard")
    # 0.0.0.0 is the new default so Tailscale peers can reach the server on
    # this host's 100.x.y.z IP. The peer-IP allowlist inside DashboardHandler
    # is the real security boundary — `--host` only controls which interfaces
    # the listening socket accepts connections on. 127.0.0.1 / localhost stay
    # supported for users who want to disable Tailscale exposure entirely.
    parser.add_argument(
        "--host",
        default="0.0.0.0",
        choices=("0.0.0.0", "127.0.0.1", "localhost"),
    )
    parser.add_argument("--port", type=int, default=8077)
    args = parser.parse_args()

    start_ppid_watchdog()

    server = ThreadingHTTPServer((args.host, args.port), DashboardHandler)
    server.daemon_threads = True

    print(f"visualizer Dashboard")
    print(f"  Local:     http://localhost:{args.port}")
    if args.host == "0.0.0.0":
        print(f"  Tailscale: http://<this-host-tailscale-ip>:{args.port}")
        print(f"  Allowed:   loopback + 100.64.0.0/10 + fd7a:115c:a1e0::/48")
    print(f"  State:     {STATE_PATH}")
    print()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")
        server.server_close()


if __name__ == "__main__":
    main()
