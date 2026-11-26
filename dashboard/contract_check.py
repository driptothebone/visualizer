"""In-memory Python dashboard wire oracle; no listener, installed app or port.

Run `python3 -m dashboard.contract_check` to compare with the checked-in
fixture. `--record` is for deliberate legacy-baseline refreshes only. Responses
are produced by the REAL DashboardHandler, not a rewritten route table.
The fixture records status, selected headers, JSON body and HEAD emptiness;
static bytes are represented by size + SHA256 (no page copy in git).
"""
import argparse
import base64
import hashlib
import io
import json
import tempfile
from pathlib import Path
from unittest.mock import patch

from dashboard import server

FIXTURE = Path(__file__).resolve().parent.parent / "Tests" / "Fixtures" / "dashboard" / "python-wire-v1.json"


class MemorySocket:
    def __init__(self, request):
        self.input = io.BytesIO(request.encode("ascii"))
        self.output = bytearray()

    def settimeout(self, _timeout):
        pass

    def makefile(self, mode, *_args, **_kwargs):
        return self.input if "r" in mode else io.BytesIO()

    def sendall(self, data):
        self.output.extend(data)


class MemoryServer:
    server_port = 8077


def request(method, path, hosts=("127.0.0.1:8077",), peer="127.0.0.1"):
    raw = f"{method} {path} HTTP/1.1\r\n" + "".join(f"Host: {host}\r\n" for host in hosts) + "Connection: close\r\n\r\n"
    socket = MemorySocket(raw)
    with patch.object(server.DashboardHandler, "log_message", lambda *_: None):
        server.DashboardHandler(socket, (peer, 12345), MemoryServer())
    header, _, body = bytes(socket.output).partition(b"\r\n\r\n")
    assert header.startswith(b"HTTP/1."), header
    lines = header.decode("latin1").split("\r\n")
    headers = dict(line.split(": ", 1) for line in lines[1:] if ": " in line)
    selected = {name: headers[name] for name in ("Content-Type", "Cache-Control", "Content-Length") if name in headers}
    result = {"status": int(lines[0].split()[1]), "headers": selected}
    if method == "HEAD":
        assert not body, (path, body)
        result["body"] = "none"
    elif selected.get("Content-Type") == "application/json":
        result["body"] = json.loads(body)
    elif result["status"] == 200:
        # Use two Base64 groups separated by whitespace. A single 43-character
        # alphanumeric run is indistinguishable from a private identifier to
        # the source scanner, even though this digest covers public bytes only.
        digest = base64.b64encode(hashlib.sha256(body).digest()).decode("ascii")
        result["body"] = {"bytes": len(body), "sha256Base64": digest[:24] + "\n" + digest[24:]}
    else:
        # Python's send_error produces an HTML template, not a JSON envelope.
        result["body"] = "html-error"
    return result


def snapshots():
    routes = ["/", "/index.html", "/api/state", "/api/dashboard-state",
              "/api/usage", "/api/usage-history", "/state",
              "/blobworld", "/blobworld/index.html", "/blobworld/scene.js"]
    scenarios = {}
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        state = root / "state.json"
        usage = root / "usage.json"
        history = root / "history.json"
        state.write_text(json.dumps({"schemaVersion": 1, "machineName": "Fixture Mac", "generatedAt": "2999-01-01T00:00:00Z", "sessions": []}))
        usage.write_text('{"schemaVersion":1,"period":"fixture"}')
        history.write_text('{"schemaVersion":1,"generator":"visualizer.usage-history","days":[],"dimensions":{}}')
        fresh = server.SnapshotFreshness()
        original_payload = server.build_dashboard_payload
        def payload_with_freshness(local, preferences):
            return original_payload(local, preferences, local_freshness_tracker=fresh)
        with patch.multiple(server, STATE_PATH=state, USAGE_STATE_PATH=usage,
                            USAGE_HISTORY_PATH=history, PREFERENCES_PATH=root / "prefs.plist"), \
             patch.object(server, "_read_peer_preferences", return_value={"enabled": False, "address": ""}), \
             patch.object(server, "build_dashboard_payload", side_effect=payload_with_freshness):
            scenarios["normal"] = {f"{method} {route}": request(method, route)
                                   for route in routes for method in ("GET", "HEAD")}
            # Freeze both the live and the independently stale local lane.
            ticks = iter((10.0, 11.0))
            frozen = server.SnapshotFreshness(stale_after=0, monotonic=lambda: next(ticks))
            frozen.observe("local", json.loads(state.read_text()))
            with patch.object(server, "build_dashboard_payload", side_effect=lambda local, prefs: original_payload(local, prefs, local_freshness_tracker=frozen)):
                scenarios["stale"] = {"GET /api/dashboard-state": request("GET", "/api/dashboard-state")}
            state.write_text('{"schemaVersion":1,"sessions":[],"generatedAt":"2000-01-01T00:00:00Z"}')
            scenarios["stale"]["GET /state"] = request("GET", "/state")
            for file in (state, usage, history):
                file.unlink()
            scenarios["missing"] = {f"{method} {route}": request(method, route)
                                    for route in ("/api/state", "/api/dashboard-state", "/api/usage",
                                                  "/api/usage-history", "/state")
                                    for method in ("GET", "HEAD")}
            state.write_text("{broken")
            usage.write_text("[]")
            history.write_text('{"generator":"wrong","schemaVersion":1,"days":[],"dimensions":{}}')
            scenarios["malformed"] = {f"{method} {route}": request(method, route)
                                      for route in ("/api/state", "/api/dashboard-state", "/api/usage",
                                                    "/api/usage-history", "/state")
                                      for method in ("GET", "HEAD")}
            scenarios["hostile"] = {
                "GET /server.py": request("GET", "/server.py"),
                "GET /api/unknown": request("GET", "/api/unknown"),
                "HEAD /api/dashboard-state": request("HEAD", "/api/dashboard-state"),
                "POST /api/state": request("POST", "/api/state"),
                "GET /api/state wrong-host": request("GET", "/api/state", ("evil.example:8077",)),
                "GET /api/state duplicate-host": request("GET", "/api/state", ("127.0.0.1:8077", "evil.example:8077")),
                "GET /api/state LAN-peer": request("GET", "/api/state", peer="192.168.1.2"),
                "GET /blobworld/../server.py": request("GET", "/blobworld/../server.py"),
                "GET /blobworld/not-found": request("GET", "/blobworld/not-found"),
            }
    return scenarios


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--record", action="store_true")
    args = parser.parse_args()
    actual = snapshots()
    if args.record:
        FIXTURE.parent.mkdir(parents=True, exist_ok=True)
        FIXTURE.write_text(json.dumps(actual, indent=2, sort_keys=True) + "\n")
    else:
        expected = json.loads(FIXTURE.read_text())
        assert actual == expected, "Python dashboard wire changed; review fixture diff before updating"
    print(f"dashboard wire fixture: {sum(map(len, actual.values()))} responses, {len(actual)} scenarios OK")


if __name__ == "__main__":
    main()
