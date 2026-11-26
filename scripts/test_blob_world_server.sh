#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
PORT=${BLOB_WORLD_TEST_PORT:-17779}
TMP=$(mktemp -d)
PID=""
CONFLICT_PID=""

cleanup() {
  if [ -n "$CONFLICT_PID" ] && kill -0 "$CONFLICT_PID" 2>/dev/null; then
    kill "$CONFLICT_PID" 2>/dev/null || true
    wait "$CONFLICT_PID" 2>/dev/null || true
  fi
  if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    kill "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP/web" "$TMP/web-escape"
printf '%s\n' 'inside' > "$TMP/web/index.html"
printf '%s\n' 'font' > "$TMP/web/font.ttf"
printf '%s\n' 'must not escape' > "$TMP/web-escape/secret.txt"
printf '%s\n' '{"schemaVersion":1,"generatedAt":"2026-08-11T00:00:00Z","sessions":[]}' > "$TMP/state.json"
ln -s "$TMP/web-escape" "$TMP/web/escape"

# The server now shares Core's reviewed network DTO instead of copying raw state.
mkdir -p "$TMP/harness/Sources/Harness"
cp "$ROOT/Tests/BlobWorldServerHarness/main.swift" "$TMP/harness/Sources/Harness/"
cp "$ROOT/visualizer/visualizer/ClaudeVisualizer/Services/BlobWorldHTTPServer.swift" "$TMP/harness/Sources/Harness/"
python3 - "$ROOT" "$TMP/harness/Package.swift" <<'PYTHON'
import json, sys
from pathlib import Path
Path(sys.argv[2]).write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "BlobHarness", platforms: [.macOS(.v14)],
 dependencies: [.package(name: "Visualizer", path: %s)],
 targets: [.executableTarget(name: "Harness", dependencies: [.product(name: "ClaudeVisualizerCore", package: "Visualizer")])])
''' % json.dumps(sys.argv[1]))
PYTHON
swift build --disable-sandbox --package-path "$TMP/harness" --product Harness
cp "$(swift build --package-path "$TMP/harness" --show-bin-path)/Harness" "$TMP/blob-world-server"

"$TMP/blob-world-server" "$PORT" "$TMP/web" "$TMP/state.json" >"$TMP/server.log" 2>&1 &
PID=$!
ready=false
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if curl --fail --silent "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 0.1
done
if [ "$ready" != true ]; then
  [ -f "$TMP/server.log" ] && /bin/cp "$TMP/server.log" /dev/stderr
  exit 1
fi

test "$(curl --fail --silent "http://127.0.0.1:$PORT/")" = inside
test "$(curl --fail --silent --output /dev/null --write-out '%{content_type}' "http://127.0.0.1:$PORT/font.ttf")" = font/ttf
curl --fail --silent --noproxy '*' "http://127.0.0.1:$PORT/healthz" | python3 -c 'import json,sys; assert json.load(sys.stdin) == {"status":"ok"}'
curl --fail --silent --noproxy '*' -g "http://[::1]:$PORT/api/state" | python3 -c 'import json,sys; assert json.load(sys.stdin)["schemaVersion"] == 1'
curl --fail --silent "http://127.0.0.1:$PORT/state" | python3 -c 'import json,sys; p=json.load(sys.stdin); assert p["schemaVersion"] == 1; assert p["sessions"] == []'
curl --fail --silent "http://127.0.0.1:$PORT/api/state" | python3 -c 'import json,sys; p=json.load(sys.stdin); assert "stale" in p and "schemaTooNew" in p'

python3 -c 'import socket,sys
port=int(sys.argv[1])
def request(payload):
    with socket.create_connection(("127.0.0.1", port)) as sock:
        sock.sendall(payload)
        out=b""
        while True:
            part=sock.recv(4096)
            if not part: break
            out += part
        return out
bad=request(b"GET / HTTP/1.1\r\nHost: attacker.invalid\r\n\r\n")
assert bad.startswith(b"HTTP/1.1 400 Bad Request\r\n"), bad[:100]
missing=request(b"GET / HTTP/1.1\r\nAccept: */*\r\n\r\n")
assert missing.startswith(b"HTTP/1.1 400 Bad Request\r\n"), missing[:100]
duplicate=request(b"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nHost: localhost\r\n\r\n")
assert duplicate.startswith(b"HTTP/1.1 400 Bad Request\r\n"), duplicate[:100]
head=request(f"HEAD / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode())
headers,body=head.split(b"\r\n\r\n",1)
assert head.startswith(b"HTTP/1.1 200 OK\r\n") and body == b""
assert b"Content-Length: 7\r\n" in headers+b"\r\n"
method=request(f"POST / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode())
assert method.startswith(b"HTTP/1.1 405 Method Not Allowed\r\n")
assert b"\r\nAllow: GET, HEAD\r\n" in method' "$PORT"

test "$(curl --path-as-is --silent --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:$PORT/../web-escape/secret.txt")" = 403
test "$(curl --path-as-is --silent --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:$PORT/escape/secret.txt")" = 403

test "$(python3 -c 'import socket,sys
s=socket.create_connection(("127.0.0.1",int(sys.argv[1]))); s.sendall(b"GET / HTTP/1.1\r\nX-Fill: "+b"x"*20000+b"\r\n\r\n"); print(s.recv(128).split()[1].decode())' "$PORT")" = 431

dd if=/dev/zero of="$TMP/web/oversized.bin" bs=1048576 count=9 2>/dev/null
test "$(curl --silent --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:$PORT/oversized.bin")" = 413

# Security audit: all state aliases project synthetic private values, and
# health stays fixed even when the state file is absent.
python3 - "$TMP/state.json" "$PORT" <<'PYTHON'
import json, pathlib, sys, urllib.request
state = pathlib.Path(sys.argv[1])
original = state.read_bytes()
marker = "synthetic-private-marker"
fixture = {"schemaVersion": 1, "machineName": marker, "unknown": marker,
           "sessions": [{"id": marker, "provider": "claude", "displayName": "Example session",
                         "cwd": "/tmp/" + marker, "goalObjective": marker,
                         "status": "working", "children": []}]}
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
def get(route):
    with opener.open("http://127.0.0.1:" + sys.argv[2] + route, timeout=3) as response:
        return response.read()
try:
    state.write_text(json.dumps(fixture))
    for route in ("/state", "/api/state", "/healthz"):
        assert marker.encode() not in get(route), route
    # Blob World labels each blob with its session's name, not a generic label.
    for route in ("/state", "/api/state"):
        names = [s.get("displayName") for s in json.loads(get(route))["sessions"]]
        assert names == ["Example session"], (route, names)
    state.unlink()
    assert json.loads(get("/healthz")) == {"status": "ok"}
    try:
        get("/api/state")
        raise AssertionError("missing state was served")
    except urllib.error.HTTPError as error:
        assert error.code == 503
        assert str(state).encode() not in error.read()
finally:
    state.write_bytes(original)
PYTHON

"$TMP/blob-world-server" "$PORT" "$TMP/web" "$TMP/state.json" >"$TMP/conflict.log" 2>&1 &
CONFLICT_PID=$!
sleep 0.4
if kill -0 "$CONFLICT_PID" 2>/dev/null; then
  printf '%s\n' 'second embedded server stayed alive after occupied-port startup' >&2
  exit 1
fi
if wait "$CONFLICT_PID"; then
  printf '%s\n' 'second embedded server exited successfully despite occupied port' >&2
  exit 1
fi
CONFLICT_PID=""

kill -TERM "$PID"
if ! wait "$PID"; then
  printf '%s\n' 'embedded server did not exit cleanly on SIGTERM' >&2
  exit 1
fi
PID=""

printf '%s\n' 'Embedded Blob World server integration tests passed'
