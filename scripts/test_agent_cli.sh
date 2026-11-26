#!/usr/bin/env bash
# agent-cli — runtime evidence for named keys, the web dashboard and Other Mac
# listeners, and the private control channel, driven by the REAL `visualizer`
# CLI against ISOLATED instances.
#
# What this is
# ------------
# The regression suite proves the rules in-process. This harness runs the real
# executables as separate processes on real sockets, so the things only a
# process on a real network address can show are shown:
#
#   (A) the 1.3.26 incident fix: Tailscale (or the local network) switched on
#       with no key stays closed and says "create a key first"; one
#       `visualizer keys create phone --scope dashboard --yes` opens it; the key is
#       required and judged (missing, wrong, wrong scope, expired, revoked) on
#       the non-loopback address, and the access log names keys, never secrets;
#   (B) the same-Mac default (no key on loopback) and "Require a key from this
#       Mac too";
#   (C) two isolated instances paired as Other Macs with one key per direction,
#       and a revoke cutting one direction off;
#   (D) the control channel: a 0600 Unix socket owned by this user, no TCP
#       listener for it, control JSON sent to a TCP listener answered as HTTP
#       and never run, a browser-shaped request refused, and exit 3 when no
#       app is running.
#
# Every instance is `VisualizerControlHost` (test-only, never shipped) with
# its own data folder under one private temporary folder made by
# `mktemp -d "$TMPDIR/vz-agentcli-runtime.XXXXXX"` (a name the regression
# suite's temp sweep never matches, so a suite running at the same time cannot
# delete it). The host refuses a data folder outside the temporary folder. It
# never touches the installed app, its settings, its Keychain items or its
# ports, and refuses to; this script refuses them too (LIVE_PORTS). Test
# ports: 28077/28078 (A), 38077/38078 (B), 28097/28098 (reachability probe),
# 28099 (the parent-process check).
#
# Cleanup: the EXIT trap stops every host by PID and removes the temporary
# folder; Ctrl-C or a TERM exits through it (exit 130). Every host also gets
# `--parent-pid` of this script and stops by itself when the script ends, even
# when it is killed with SIGKILL and no trap runs.
#
# No secret is ever on a command line (where `ps` shows it): curl reads each
# key from a header file (`-H @file`) or a form file (`--data-urlencode
# token@file`) in the private scratch folder, and the leak check reads the
# secrets as a pattern file (`grep -F -f`).
#
# The macOS application firewall may ask once whether VisualizerControlHost may
# accept incoming connections when it first listens on a network address. This
# script never changes firewall settings; if the address cannot be reached it
# says which addresses worked.
#
# Run: bash scripts/test_agent_cli.sh   (macOS; prints PASS/FAIL per check,
# WARN for a finding outside this harness's contract, and exits non-zero when
# any check fails). To keep the evidence: ... | tee runtime-demo.log
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$ROOT"

if [ "$(uname -s)" != "Darwin" ]; then
    printf '%s\n' 'agent-cli harness: macOS only' >&2
    exit 2
fi

A_DASH=28077
A_PEER=28078
B_DASH=38077
B_PEER=38078
P_DASH=28097
P_PEER=28098
W_DASH=28099
TEST_PORTS="$A_DASH $A_PEER $B_DASH $B_PEER $P_DASH $P_PEER $W_DASH"
# The installed apps' ports (Blob World, web dashboard, Other Mac, agent API,
# Voice Hub): never bound, never dialled. Listed only so the guard below can
# refuse them.
LIVE_PORTS="7777 8077 8078 8079 8788"
AUTH_SCHEME=Bearer
WRONG_KEY=vz-aaaaaa-bbbbbb-cccccc-dddddd

for port in $TEST_PORTS; do
    for live in $LIVE_PORTS; do
        if [ "$port" = "$live" ]; then
            printf 'agent-cli harness: refusing test port %s, a live port of an installed app\n' "$port" >&2
            exit 2
        fi
    done
done

# Every file this script writes is private (the scratch folder holds keys).
umask 077
TEMP_ROOT="${TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR)}"
TEMP_ROOT="${TEMP_ROOT%/}"
WORK=$(mktemp -d "$TEMP_ROOT/vz-agentcli-runtime.XXXXXX")
chmod 700 "$WORK"
mkdir -m 700 "$WORK/bin" "$WORK/scratch"
OUT="$WORK/scratch/out.txt"
ERR="$WORK/scratch/err.txt"
BODY="$WORK/scratch/body.txt"
HEADERS="$WORK/scratch/headers.txt"
HOST_PIDS=""
SECRETS_FILE="$WORK/scratch/secrets.txt"
: >"$SECRETS_FILE"

cleanup() {
    local pid
    for pid in $HOST_PIDS; do
        if kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
        fi
    done
    for pid in $HOST_PIDS; do
        wait "$pid" 2>/dev/null || true
    done
    rm -rf "$WORK"
}
# The EXIT trap does the cleaning; an interrupt only exits, through it. (A
# cleanup run from the INT trap deleted $WORK and then let the script carry
# on against deleted folders.)
trap cleanup EXIT
trap 'exit 130' INT TERM

PASSES=0
FAILURES=0
SKIPS=0
WARNINGS=0
section() { printf '\n==== %s ====\n' "$*"; }
note() { printf '  %s\n' "$*"; }
pass() { printf '  PASS  %s\n' "$*"; PASSES=$((PASSES + 1)); }
fail() { printf '  FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
skip() { printf '  SKIP  %s\n' "$*"; SKIPS=$((SKIPS + 1)); }
# A finding outside this harness's contract: printed and counted, not a failure.
warn() { printf '  WARN  %s\n' "$*"; WARNINGS=$((WARNINGS + 1)); }
expect_eq() {
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', expected '$3')"; fi
}
expect_true() {
    if [ "$2" = "true" ]; then pass "$1"; else fail "$1 (got '$2')"; fi
}

# jget FILE EXPRESSION — one value from a JSON file; `d` is the document.
jget() {
    python3 - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    value = eval(sys.argv[2], {"d": d, "any": any, "all": all, "len": len})
except Exception as error:
    value = "<unreadable: %s>" % type(error).__name__
if isinstance(value, bool):
    value = "true" if value else "false"
print(value)
PY
}

# ---------------------------------------------------------------- build ----

section 'Build the test host and the CLI'
BUILD_LOG="$WORK/scratch/build.log"
if ! swift build --product VisualizerControlHost >"$BUILD_LOG" 2>&1 \
    || ! swift build --product visualizer-api >>"$BUILD_LOG" 2>&1; then
    tail -40 "$BUILD_LOG"
    printf '%s\n' 'agent-cli harness: the build failed' >&2
    exit 1
fi
BIN_DIR=$(swift build --product VisualizerControlHost --show-bin-path)
HOST_BIN="$BIN_DIR/VisualizerControlHost"
CLI_REAL="$BIN_DIR/visualizer-api"
# The one binary answers to two names; as `visualizer` it is the full CLI.
ln -s "$CLI_REAL" "$WORK/bin/visualizer"
CLI="$WORK/bin/visualizer"
[ -x "$HOST_BIN" ] && [ -x "$CLI" ] || { printf '%s\n' 'agent-cli harness: an executable is missing' >&2; exit 1; }
pass 'VisualizerControlHost and visualizer-api built; the CLI is linked as "visualizer"'

for port in $TEST_PORTS; do
    if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
        printf 'agent-cli harness: test port %s is already in use\n' "$port" >&2
        exit 1
    fi
done
pass 'every test port is free before the run'

# ---------------------------------------------------------------- hosts ----

# start_host NAME FOLDER DASHBOARD_PORT PEER_PORT [PARENT_PID] — starts one
# host in THIS shell (so the trap can stop it) and sets STARTED_PID. The host
# stops by itself when PARENT_PID (default: this script) ends.
start_host() {
    local name="$1" dir="$2" dash="$3" peer="$4" parent="${5:-$$}" log="$WORK/host-$1.log" pid waited
    mkdir -m 700 "$dir"
    printf '{"schemaVersion":1,"machineName":"isolated-%s","generatedAt":"%s","sessions":[{"id":"demo-%s","provider":"claude","status":"working","displayName":"demo-project","contextFraction":0.42,"contextLimit":200000,"children":[]}]}\n' \
        "$name" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$name" >"$dir/state.json"
    "$HOST_BIN" --data-dir "$dir" --dashboard-port "$dash" --peer-port "$peer" --parent-pid "$parent" \
        --page "$ROOT/dashboard/index.html" >"$log" 2>&1 &
    pid=$!
    HOST_PIDS="$HOST_PIDS $pid"
    waited=0
    until grep -q "^READY $pid\$" "$log" 2>/dev/null; do
        if ! kill -0 "$pid" 2>/dev/null || [ "$waited" -ge 100 ]; then
            cat "$log" >&2
            printf 'agent-cli harness: host %s did not become ready\n' "$name" >&2
            exit 1
        fi
        sleep 0.1
        waited=$((waited + 1))
    done
    STARTED_PID="$pid"
}

socket_of() {
    case "$1" in
        A) printf '%s\n' "$WORK/a/control.sock" ;;
        B) printf '%s\n' "$WORK/b/control.sock" ;;
        P) printf '%s\n' "$WORK/p/control.sock" ;;
    esac
}

# cli INSTANCE ARGS... — runs `visualizer ARGS` against one instance's socket,
# prints the command and its output; RC holds the exit status.
cli() {
    local instance="$1"
    shift
    printf '\n  [%s] $ visualizer %s\n' "$instance" "$*"
    RC=0
    VISUALIZER_CONTROL_SOCKET="$(socket_of "$instance")" "$CLI" "$@" >"$OUT" 2>"$ERR" || RC=$?
    sed 's/^/        /' "$OUT"
    sed 's/^/        stderr: /' "$ERR"
    printf '        (exit %s)\n' "$RC"
}

# cli_quiet INSTANCE ARGS... — the same, without printing (for polling).
cli_quiet() {
    local instance="$1"
    shift
    RC=0
    VISUALIZER_CONTROL_SOCKET="$(socket_of "$instance")" "$CLI" "$@" >"$OUT" 2>"$ERR" || RC=$?
}

remember_secret() { printf '%s\n' "$1" >>"$SECRETS_FILE"; }

# Key material reaches curl through files in the private scratch folder,
# never as an argument: any process's arguments are visible to `ps` while the
# key is valid on a network address. The shell's printf is a builtin and
# starts no process.
# auth_header NAME SECRET — AUTH_FILE: one `Authorization` header line (-H @file).
auth_header() {
    AUTH_FILE="$WORK/scratch/header-$1.txt"
    printf 'Authorization: %s %s\n' "$AUTH_SCHEME" "$2" >"$AUTH_FILE"
}
# cookie_header NAME COOKIE — COOKIE_FILE: one `Cookie` header line (-H @file).
cookie_header() {
    COOKIE_FILE="$WORK/scratch/cookie-$1.txt"
    printf 'Cookie: %s\n' "$2" >"$COOKIE_FILE"
}
# login_form NAME SECRET — FORM_FILE: the key alone (--data-urlencode token@file).
login_form() {
    FORM_FILE="$WORK/scratch/form-$1.txt"
    printf '%s' "$2" >"$FORM_FILE"
}

# http DESCRIPTION -- CURL_ARGUMENTS... — one request; prints the description
# (never a secret), the status, Location and a shortened Set-Cookie.
# CODE holds the status ("000" when nothing answered), CURL_RC curl's exit.
http() {
    local description="$1"
    shift 2
    printf '\n  $ curl %s\n' "$description"
    CURL_RC=0
    : >"$HEADERS"
    : >"$BODY"
    CODE=$(curl -sS -m 5 -o "$BODY" -D "$HEADERS" -w '%{http_code}' "$@" 2>"$ERR") || CURL_RC=$?
    [ -n "$CODE" ] || CODE=000
    if [ "$CURL_RC" -ne 0 ]; then
        printf '        no answer (curl exit %s): %s\n' "$CURL_RC" "$(tr -d '\r' <"$ERR" | head -1)"
    else
        printf '        HTTP %s' "$CODE"
        local location cookie
        location=$(grep -i '^location:' "$HEADERS" | tr -d '\r' | sed 's/^[^:]*: *//' || true)
        cookie=$(grep -i '^set-cookie:' "$HEADERS" | tr -d '\r' | sed 's/^[^:]*: *//' || true)
        [ -z "$location" ] || printf ' · Location: %s' "$location"
        [ -z "$cookie" ] || printf ' · Set-Cookie: %s…; %s' "$(printf '%s' "$cookie" | cut -c1-29)" \
            "$(printf '%s' "$cookie" | sed 's/^[^;]*; *//')"
        printf '\n'
    fi
}

# raw_tcp HOST PORT TEXT — sends TEXT as-is and prints the first answer line.
raw_tcp() {
    python3 - "$1" "$2" "$3" <<'PY'
import socket, sys
host, port, text = sys.argv[1], int(sys.argv[2]), sys.argv[3].encode().decode("unicode_escape").encode()
try:
    connection = socket.create_connection((host, port), timeout=4)
    connection.sendall(text)
    data = b""
    while b"\r\n" not in data and len(data) < 4096:
        chunk = connection.recv(4096)
        if not chunk:
            break
        data += chunk
    connection.close()
    print(data.split(b"\r\n")[0].decode("utf-8", "replace") or "<closed without an answer>")
except Exception as error:
    print("<no answer: %s>" % type(error).__name__)
PY
}

# wait_peer INSTANCE CONNECTION SECONDS — polls `peer status` until it reads CONNECTION.
wait_peer() {
    local instance="$1" wanted="$2" limit="$3" waited=0 connection=""
    while [ "$waited" -lt "$((limit * 2))" ]; do
        cli_quiet "$instance" peer status --json
        connection=$(jget "$OUT" "d['result']['connection']")
        [ "$connection" = "$wanted" ] && break
        sleep 0.5
        waited=$((waited + 1))
    done
    PEER_CONNECTION="$connection"
}

# has_event FILE CONDITION — whether any access-log event matches.
has_event() {
    jget "$1" "any($2 for e in d['result']['events'])"
}

# --------------------------------------------------- addresses to test ----

section 'This Mac'"'"'s non-loopback addresses'
in_tailscale_range() {
    local first second rest
    IFS=. read -r first second rest <<<"$1"
    [ "$first" = 100 ] && [ "$second" -ge 64 ] && [ "$second" -le 127 ]
}
in_lan_range() {
    local first second rest
    IFS=. read -r first second rest <<<"$1"
    [ "$first" = 10 ] && return 0
    [ "$first" = 192 ] && [ "$second" = 168 ] && return 0
    [ "$first" = 172 ] && [ "$second" -ge 16 ] && [ "$second" -le 31 ] && return 0
    return 1
}
TS_IP=""
LAN_IP=""
for interface in $(ifconfig -l); do
    for address in $(ifconfig "$interface" 2>/dev/null | awk '$1 == "inet" {print $2}'); do
        case "$interface" in
            utun*)
                if [ -z "$TS_IP" ] && in_tailscale_range "$address"; then TS_IP="$address"; fi ;;
            lo*) ;;
            *)
                if [ -z "$LAN_IP" ] && in_lan_range "$address"; then LAN_IP="$address"; fi ;;
        esac
    done
done
note "Tailscale IPv4 (100.64.0.0/10 on a utun interface): ${TS_IP:-none}"
note "Local-network IPv4 (private range, not utun):          ${LAN_IP:-none}"

# ------------------------------------------------- reachability probe ----

REMOTE_NET=""
REMOTE_IP=""
REACHED=""
UNREACHED=""
if [ -z "$TS_IP" ] && [ -z "$LAN_IP" ]; then
    skip 'no Tailscale or local-network IPv4 address: the non-loopback checks are skipped'
else
    section '0. Reachability probe (a throwaway instance on ports 28097/28098)'
    note 'Which non-loopback address of this Mac actually reaches a host listening on it?'
    start_host P "$WORK/p" "$P_DASH" "$P_PEER"
    P_PID="$STARTED_PID"
    cli P settings set network.dashboard on --yes
    [ -z "$TS_IP" ] || cli P network dashboard tailscale on --yes
    [ -z "$LAN_IP" ] || cli P network dashboard lan on --yes
    cli P keys create probe --scope dashboard --yes
    remember_secret "$(grep -E '^vz-' "$OUT" | head -1)"
    for candidate in "tailscale $TS_IP" "lan $LAN_IP"; do
        set -- $candidate
        [ -n "${2:-}" ] || continue
        http "http://$2:$P_DASH/login (no key; a remote client is shown the sign-in form)" -- "http://$2:$P_DASH/login"
        if [ "$CODE" = 200 ]; then
            REACHED="$REACHED $1=$2"
            [ -n "$REMOTE_IP" ] || { REMOTE_NET="$1"; REMOTE_IP="$2"; }
        else
            UNREACHED="$UNREACHED $1=$2"
        fi
    done
    cli P quit
    wait "$P_PID" 2>/dev/null || true
    note "reached:${REACHED:- none}"
    note "not reached:${UNREACHED:- none}"
    if [ -n "$REMOTE_IP" ]; then
        pass "a non-loopback address reaches the isolated host: $REMOTE_NET $REMOTE_IP (Tailscale is tried first)"
    else
        fail "no non-loopback address reached the isolated host (the macOS firewall may be dropping it); tried:$UNREACHED"
    fi
fi

# ------------------------------------------------------------ part A ----

section "A. Incident fix on instance A (ports $A_DASH/$A_PEER)"
A_DIR="$WORK/a"
start_host A "$A_DIR" "$A_DASH" "$A_PEER"
A_PID="$STARTED_PID"
note "instance A: PID $A_PID, data folder <work>/a"

note 'A listener that cannot start is not recorded as on, so asking again retries:'
note "another program holds 0.0.0.0:$A_DASH for a moment, as a dashboard service on every address does."
note '(macOS would let a bind with SO_REUSEADDR take 127.0.0.1 from it; the host must refuse instead.)'
BLOCKER_LOG="$WORK/scratch/blocker.log"
python3 - "$A_DASH" >"$BLOCKER_LOG" 2>&1 <<'PY' &
import socket, sys, time
blocker = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
blocker.bind(("0.0.0.0", int(sys.argv[1])))
blocker.listen(1)
print("holding", flush=True)
time.sleep(60)
PY
BLOCKER_PID=$!
HOST_PIDS="$HOST_PIDS $BLOCKER_PID"
waited=0
until grep -q holding "$BLOCKER_LOG" 2>/dev/null || [ "$waited" -ge 50 ]; do sleep 0.1; waited=$((waited + 1)); done
cli A settings set network.dashboard on --json --yes
expect_eq 'with the port held by another program, the dashboard is not recorded as on' \
    "$(jget "$OUT" "d['result']['setting']['value']")" false
expect_true '... and the answer says it could not start' \
    "$(jget "$OUT" "any('could not start' in w for w in d['result']['warnings'])")"
expect_true '... because another program is on the port' \
    "$(jget "$OUT" "any('in use by another program' in w for w in d['result']['warnings'])")"
cli A settings set network.dashboard off --json
expect_eq 'a request that changes nothing (network.dashboard off while off) answers changed=false' \
    "$(jget "$OUT" "d['result']['changed']")" false
expect_eq '... and does not repeat the earlier "could not start"' \
    "$(jget "$OUT" "any('could not start' in w for w in d['result']['warnings'])")" false
kill -TERM "$BLOCKER_PID" 2>/dev/null || true
wait "$BLOCKER_PID" 2>/dev/null || true
cli A settings set network.dashboard on --yes
expect_eq 'once the port is free, the same command starts it (settings set network.dashboard on)' "$RC" 0
cli A network status --json
expect_true '... and the dashboard is running' \
    "$(jget "$OUT" "[l['running'] for l in d['result']['listeners'] if l['name']=='dashboard'][0]")"

if [ -n "$REMOTE_IP" ]; then
    NET="$REMOTE_NET"
    IP="$REMOTE_IP"
    BASE="http://$IP:$A_DASH"
    cli A network dashboard "$NET" on
    expect_eq "network dashboard $NET on" "$RC" 0
    cli A network status
    cli A network status --json
    expect_eq "with no key, $NET stays closed with reason no_key" \
        "$(jget "$OUT" "[n['closedReason'] for l in d['result']['listeners'] if l['name']=='dashboard' for n in l['networks'] if n['network']=='$NET'][0]")" no_key
    http "$BASE/  (no key exists yet)" -- "$BASE/"
    expect_eq "nothing listens on $IP:$A_DASH while no key exists (curl cannot connect)" "$CURL_RC" 7

    cli A keys create phone --scope dashboard --yes
    expect_eq 'keys create phone --scope dashboard' "$RC" 0
    PHONE_KEY=$(grep -E '^vz-' "$OUT" | head -1)
    remember_secret "$PHONE_KEY"
    expect_eq 'the secret is printed once, on its own line' "$(grep -cE '^vz-' "$OUT")" 1
    if grep -q "http://$IP:$A_DASH/" "$OUT"; then pass "keys create prints the dashboard URL http://$IP:$A_DASH/"; else fail 'keys create printed no dashboard URL'; fi
    cli A network status --json
    expect_true "$NET is open once a dashboard key exists" \
        "$(jget "$OUT" "[n['open'] for l in d['result']['listeners'] if l['name']=='dashboard' for n in l['networks'] if n['network']=='$NET'][0]")"

    http "$BASE/  (no key)" -- "$BASE/"
    expect_eq 'GET / without a key: 303' "$CODE" 303
    expect_eq '... to /login' "$(grep -i '^location:' "$HEADERS" | tr -d '\r' | sed 's/^[^:]*: *//')" /login
    http "$BASE/api/state  (no key)" -- "$BASE/api/state"
    expect_eq 'GET /api/state without a key: 403' "$CODE" 403
    login_form wrong "$WRONG_KEY"
    http "-X POST $BASE/login  (a wrong key, read from a form file)" -- -X POST -H "Origin: $BASE" --data-urlencode "token@$FORM_FILE" "$BASE/login"
    expect_eq 'POST /login with a wrong key: 403' "$CODE" 403
    login_form phone "$PHONE_KEY"
    http "-X POST $BASE/login  (the phone key, read from a form file)" -- -X POST -H "Origin: $BASE" --data-urlencode "token@$FORM_FILE" "$BASE/login"
    expect_eq 'POST /login with the phone key: 303' "$CODE" 303
    COOKIE=$(grep -i '^set-cookie:' "$HEADERS" | tr -d '\r' | sed 's/^[^:]*: *//; s/;.*//' || true)
    if printf '%s' "$COOKIE" | grep -q '^visualizer_dashboard='; then pass '... with a session cookie'; else fail 'no session cookie was issued'; fi
    cookie_header phone "$COOKIE"
    PHONE_COOKIE_FILE="$COOKIE_FILE"
    http "$BASE/  (the session cookie)" -- -H "@$PHONE_COOKIE_FILE" "$BASE/"
    expect_eq 'GET / with the session cookie: 200' "$CODE" 200
    if grep -qi '<html' "$BODY"; then pass '... and it is the dashboard page'; else fail 'the page is not the dashboard'; fi
    auth_header phone "$PHONE_KEY"
    PHONE_AUTH_FILE="$AUTH_FILE"
    http "$BASE/api/state  (the phone key in an Authorization header)" -- -H "@$PHONE_AUTH_FILE" "$BASE/api/state"
    expect_eq 'GET /api/state with the key in an Authorization header: 200' "$CODE" 200
    if grep -q '"schemaVersion"' "$BODY"; then pass '... with the projected state document'; else fail 'the state document is missing'; fi

    cli A keys create spare-peer --scope peer --yes
    SPARE_KEY=$(grep -E '^vz-' "$OUT" | head -1)
    remember_secret "$SPARE_KEY"
    auth_header spare "$SPARE_KEY"
    http "$BASE/api/state  (a peer-scope key)" -- -H "@$AUTH_FILE" "$BASE/api/state"
    expect_eq 'a valid key for the Other Mac listener is refused by the dashboard: 403' "$CODE" 403

    # At least 10 seconds: `date` cuts to whole seconds, and the key must
    # outlive the CLI start, the key-file write, the rebind and one request.
    EXPIRES=$(date -u -v+10S +%Y-%m-%dT%H:%M:%SZ)
    note '(the expiry grammar has h, d, w, a date or an ISO time; 10 seconds ahead is given as an ISO time)'
    cli A keys create short-lived --scope dashboard --expires "$EXPIRES" --yes
    SHORT_KEY=$(grep -E '^vz-' "$OUT" | head -1)
    remember_secret "$SHORT_KEY"
    auth_header short "$SHORT_KEY"
    http "$BASE/api/state  (short-lived, before it expires)" -- -H "@$AUTH_FILE" "$BASE/api/state"
    expect_eq 'the short-lived key works before it expires: 200' "$CODE" 200
    sleep 11
    http "$BASE/api/state  (short-lived, after it expired)" -- -H "@$AUTH_FILE" "$BASE/api/state"
    expect_eq 'an expired key is refused: 403' "$CODE" 403
    cli A keys list

    note 'A second dashboard key keeps the network open after the phone is revoked,'
    note 'so the refused session can be seen as an HTTP answer before the last key goes.'
    cli A keys create tablet --scope dashboard --yes
    remember_secret "$(grep -E '^vz-' "$OUT" | head -1)"
    cli A keys revoke phone
    expect_eq 'keys revoke without --yes is refused (exit 4)' "$RC" 4
    cli A keys revoke phone --yes
    expect_eq 'keys revoke phone --yes' "$RC" 0
    http "$BASE/  (the phone's session cookie, after the revoke)" -- -H "@$PHONE_COOKIE_FILE" "$BASE/"
    expect_eq "the revoked key's session no longer opens the page (303 to /login)" "$CODE" 303
    http "$BASE/api/state  (the revoked phone key)" -- -H "@$PHONE_AUTH_FILE" "$BASE/api/state"
    expect_eq 'the revoked key itself is refused: 403' "$CODE" 403
    cli A keys revoke phone --yes --json
    expect_eq 'revoking phone again is safe to repeat (exit 0)' "$RC" 0
    expect_eq '... and says nothing changed' "$(jget "$OUT" "d['result']['changed']")" false
    cli A keys revoke tablet --yes
    cli A network status --json
    expect_eq "with no valid dashboard key left, $NET is closed again (no_key)" \
        "$(jget "$OUT" "[n['closedReason'] for l in d['result']['listeners'] if l['name']=='dashboard' for n in l['networks'] if n['network']=='$NET'][0]")" no_key
    http "$BASE/  (the session cookie, after the last key went)" -- -H "@$PHONE_COOKIE_FILE" "$BASE/"
    expect_eq "the network address is closed: curl cannot connect" "$CURL_RC" 7

    cli A access-log
    cli A access-log --json --listener dashboard
    expect_true 'access log: a request with no key, by reason (missing)' "$(has_event "$OUT" "e['network']=='$NET' and e['auth']=='missing'")"
    expect_true 'access log: the wrong key, refused (wrong, 403)' "$(has_event "$OUT" "e['auth']=='wrong' and e['status']==403 and e['key'] is None")"
    expect_true 'access log: the phone key, by name (key)' "$(has_event "$OUT" "e['key']=='phone' and e['auth']=='key'")"
    expect_true 'access log: the phone session, by key name (session, 200)' "$(has_event "$OUT" "e['key']=='phone' and e['auth']=='session' and e['status']==200")"
    expect_true 'access log: the peer key on the dashboard (wrong_scope, spare-peer)' "$(has_event "$OUT" "e['key']=='spare-peer' and e['auth']=='wrong_scope'")"
    expect_true 'access log: the expired key, by name (expired, short-lived)' "$(has_event "$OUT" "e['key']=='short-lived' and e['auth']=='expired'")"
    expect_true 'access log: the revoked key, by name (revoked, phone)' "$(has_event "$OUT" "e['key']=='phone' and e['auth']=='revoked'")"
else
    skip 'part A non-loopback checks (no reachable non-loopback address)'
fi

# ------------------------------------------------------------ part B ----

section 'B. Same-Mac default and "Require a key from this Mac too" (instance A, loopback)'
LOOP="http://127.0.0.1:$A_DASH"
http "$LOOP/  (this Mac, no key)" -- "$LOOP/"
expect_eq 'this Mac reads its dashboard with no key: 200' "$CODE" 200
http "$LOOP/api/state  (this Mac, no key)" -- "$LOOP/api/state"
expect_eq 'and its state: 200' "$CODE" 200
cli A keys create this-mac --scope dashboard --yes
LOCAL_KEY=$(grep -E '^vz-' "$OUT" | head -1)
remember_secret "$LOCAL_KEY"
if [ -n "$REMOTE_IP" ]; then
    # The incident flow: the dashboard closed its network address seconds ago
    # (part A's last revoke) and the connections it served there are still in
    # TIME_WAIT. A new key must reopen the address at once (SO_REUSEADDR), or
    # at the latest on the 2-second timer's retry.
    REOPENED=false
    waited=0
    while [ "$waited" -lt 10 ]; do
        cli_quiet A network status --json
        if [ "$(jget "$OUT" "'$IP' in [a for l in d['result']['listeners'] if l['name']=='dashboard' for n in l['networks'] for a in n['addresses']]")" = true ]; then
            REOPENED=true
            break
        fi
        sleep 0.5
        waited=$((waited + 1))
    done
    cli A network status
    if [ "$REOPENED" = true ]; then
        pass "a new key right after the last revoke reopens $IP:$A_DASH"
        http "$BASE/  (the reopened address, no key)" -- "$BASE/"
        expect_eq '... and it answers (303 to /login)' "$CODE" 303
    else
        fail "a new key right after the last revoke did NOT reopen $IP:$A_DASH within 5 seconds: $(jget "$OUT" "[l['failure'] for l in d['result']['listeners'] if l['name']=='dashboard'][0]")"
    fi
fi
cli A network require-key on
expect_eq 'network require-key on' "$RC" 0
http "$LOOP/  (this Mac, no key, require-key on)" -- "$LOOP/"
expect_eq 'with require-key on, this Mac without a key is sent to sign in: 303' "$CODE" 303
http "$LOOP/api/state  (this Mac, no key, require-key on)" -- "$LOOP/api/state"
expect_eq '... and its data is refused: 403' "$CODE" 403
auth_header wrong "$WRONG_KEY"
http "$LOOP/api/state  (this Mac, a wrong key)" -- -H "@$AUTH_FILE" "$LOOP/api/state"
expect_eq '... a wrong key is refused: 403' "$CODE" 403
auth_header this-mac "$LOCAL_KEY"
http "$LOOP/api/state  (this Mac, the this-mac key)" -- -H "@$AUTH_FILE" "$LOOP/api/state"
expect_eq '... and a valid key is served: 200' "$CODE" 200
cli A network require-key off --yes
http "$LOOP/  (this Mac, no key, require-key off again)" -- "$LOOP/"
expect_eq 'require-key off: this Mac needs no key again: 200' "$CODE" 200
cli A keys revoke this-mac --yes

# ------------------------------------------------------------ part C ----

section "C. Two instances paired as Other Macs (B on ports $B_DASH/$B_PEER)"
if [ -n "$REMOTE_IP" ]; then
    B_DIR="$WORK/b"
    start_host B "$B_DIR" "$B_DASH" "$B_PEER"
    B_PID="$STARTED_PID"
    note "instance B: PID $B_PID, data folder <work>/b"
    ADDRESS_OPTION="--$NET"

    note 'A shares itself with B, with one key for B.'
    cli A network other-mac on --yes
    cli A network other-mac "$NET" on
    cli A keys create mac-b --scope peer --yes
    MAC_B_KEY=$(grep -E '^vz-' "$OUT" | head -1)
    remember_secret "$MAC_B_KEY"
    note 'B reads A with that key.'
    cli B network other-mac on --yes
    printf '\n  [B] $ printf %%s "$MAC_B_KEY" | visualizer peer key set --yes\n'
    RC=0
    printf '%s' "$MAC_B_KEY" | VISUALIZER_CONTROL_SOCKET="$(socket_of B)" "$CLI" peer key set --yes >"$OUT" 2>"$ERR" || RC=$?
    sed 's/^/        /' "$OUT"
    printf '        (exit %s)\n' "$RC"
    expect_eq 'peer key set reads the key from standard input' "$RC" 0
    cli B peer address "$ADDRESS_OPTION" "$IP:$A_PEER"
    expect_eq "peer address $ADDRESS_OPTION $IP:$A_PEER" "$RC" 0
    wait_peer B live 15
    cli B peer status
    expect_eq "B reads A over $NET with the key mac-b: live" "$PEER_CONNECTION" live
    cli A access-log --json --listener peer
    expect_true "A's access log: key mac-b granted over $NET (200)" \
        "$(has_event "$OUT" "e['key']=='mac-b' and e['auth']=='key' and e['status']==200 and e['network']=='$NET'")"

    note 'Revoke mac-b on A. spare-peer (from part A) keeps A'"'"'s address open, so the'
    note 'next poll from B reaches A and is refused by name rather than not connecting.'
    cli A keys revoke mac-b --yes
    wait_peer B unreachable 10
    cli B peer status
    expect_eq 'after the revoke B can no longer read A (unreachable)' "$PEER_CONNECTION" unreachable
    if grep -q 'HTTP 403' "$OUT"; then pass "... because A refused B's key (HTTP 403)"; else fail 'B does not report the refusal'; fi
    cli A access-log --json --listener peer
    expect_true "A's access log: key mac-b refused as revoked (403)" \
        "$(has_event "$OUT" "e['key']=='mac-b' and e['auth']=='revoked' and e['status']==403")"

    note 'The other direction: B shares itself with A, with its own key mac-a.'
    cli B network other-mac "$NET" on
    cli B keys create mac-a --scope peer --yes
    MAC_A_KEY=$(grep -E '^vz-' "$OUT" | head -1)
    remember_secret "$MAC_A_KEY"
    printf '\n  [A] $ printf %%s "$MAC_A_KEY" | visualizer peer key set --yes\n'
    RC=0
    printf '%s' "$MAC_A_KEY" | VISUALIZER_CONTROL_SOCKET="$(socket_of A)" "$CLI" peer key set --yes >"$OUT" 2>"$ERR" || RC=$?
    sed 's/^/        /' "$OUT"
    printf '        (exit %s)\n' "$RC"
    cli A peer address "$ADDRESS_OPTION" "$IP:$B_PEER"
    wait_peer A live 15
    cli A peer status
    expect_eq "A reads B over $NET with the key mac-a: live" "$PEER_CONNECTION" live
    cli B access-log --json --listener peer
    expect_true "B's access log: key mac-a granted over $NET (200)" \
        "$(has_event "$OUT" "e['key']=='mac-a' and e['auth']=='key' and e['status']==200 and e['network']=='$NET'")"
    cli B network status
else
    skip 'part C (no reachable non-loopback address)'
fi

# ------------------------------------------------------------ part D ----

section 'D. The control channel (instance A)'
SOCK="$A_DIR/control.sock"
printf '\n  $ stat -f "%%Sp %%Su %%Lp" <work>/a/control.sock\n'
SOCKET_STAT=$(stat -f '%Sp %Su %Lp' "$SOCK")
note "$SOCKET_STAT"
expect_eq 'the control socket is a socket with mode 0600' "$(stat -f '%Sp %Lp' "$SOCK")" 'srw------- 600'
expect_eq '... owned by this user' "$(stat -f '%Su' "$SOCK")" "$(id -un)"
expect_eq "its folder is private (0700)" "$(stat -f '%Lp' "$A_DIR")" 700
expect_eq 'the key list is private (0600)' "$(stat -f '%Lp' "$A_DIR/access-keys.json")" 600

printf '\n  $ lsof -nP -a -p %s -U\n' "$A_PID"
lsof -nP -a -p "$A_PID" -U 2>/dev/null | sed 's/^/        /' || true
if lsof -nP -a -p "$A_PID" -U 2>/dev/null | grep -q 'control.sock'; then
    pass 'lsof shows the control channel as a Unix socket'
else
    fail 'lsof does not show the control socket'
fi
printf '\n  $ lsof -nP -a -p %s -iTCP -sTCP:LISTEN\n' "$A_PID"
lsof -nP -a -p "$A_PID" -iTCP -sTCP:LISTEN 2>/dev/null | sed 's/^/        /' || true
TCP_PORTS=$(lsof -nP -a -p "$A_PID" -iTCP -sTCP:LISTEN 2>/dev/null | grep -Eo ':[0-9]+ \(LISTEN\)' | grep -Eo '[0-9]+' | sort -u | tr '\n' ' ' || true)
EXPECTED_PORTS="$A_DASH "
[ -z "$REMOTE_IP" ] || EXPECTED_PORTS="$A_DASH $A_PEER "
expect_eq "the only TCP listeners are the web dashboard and Other Mac ports (none for the control channel)" \
    "$TCP_PORTS" "$EXPECTED_PORTS"

CONTROL_LINE='{"v":1,"command":"keys.create","args":{"name":"via-http","scope":["dashboard"]}}\r\n\r\n'
printf '\n  $ (a control request line, sent raw to the dashboard TCP port %s)\n' "$A_DASH"
ANSWER=$(raw_tcp 127.0.0.1 "$A_DASH" "$CONTROL_LINE")
note "$ANSWER"
case "$ANSWER" in HTTP/1.1\ 4*) pass 'the dashboard port answers it as HTTP (4xx)' ;; *) fail "unexpected answer: $ANSWER" ;; esac
if [ -n "$REMOTE_IP" ]; then
    # A's Other Mac listener runs only when part C started it.
    printf '\n  $ (the same line, sent raw to the Other Mac TCP port %s)\n' "$A_PEER"
    ANSWER=$(raw_tcp 127.0.0.1 "$A_PEER" "$CONTROL_LINE")
    note "$ANSWER"
    case "$ANSWER" in HTTP/1.1\ 4*) pass 'the Other Mac port answers it as HTTP (4xx)' ;; *) fail "unexpected answer: $ANSWER" ;; esac
    printf '\n  $ (the same line, sent raw to %s:%s)\n' "$IP" "$A_PEER"
    ANSWER=$(raw_tcp "$IP" "$A_PEER" "$CONTROL_LINE")
    note "$ANSWER"
    case "$ANSWER" in HTTP/1.1\ 4*) pass "the network address answers it as HTTP (4xx)" ;; *) fail "unexpected answer: $ANSWER" ;; esac
fi
cli A keys list --all --json
expect_eq 'and nothing was run: no key named via-http exists' "$(jget "$OUT" "len([k for k in d['result']['keys'] if k['name']=='via-http'])")" 0

VOLUME_ROUTE="/.vol/$(stat -f '%d' "$A_DIR")/$(stat -f '%i' "$A_DIR")/control.sock"
note "(curl reaches the socket through its short volume route, as the CLI does: $VOLUME_ROUTE)"
printf '\n  $ curl --unix-socket <control.sock> --http0.9 -H "Origin: http://example.invalid" http://localhost/\n'
BROWSER=$(curl -sS -m 5 --http0.9 --unix-socket "$VOLUME_ROUTE" -H 'Origin: http://example.invalid' http://localhost/ 2>&1 || true)
note "$BROWSER"
if printf '%s' "$BROWSER" | grep -q 'browser_request_refused'; then
    pass 'a browser-shaped request on the control socket is refused (browser_request_refused)'
else
    fail 'the browser-shaped request was not refused'
fi

printf '\n  [-] $ visualizer --socket <work>/a/missing.sock keys list --json\n'
RC=0
"$CLI" --socket "$A_DIR/missing.sock" keys list --json >"$OUT" 2>"$ERR" || RC=$?
sed 's/^/        /' "$OUT"
printf '        (exit %s)\n' "$RC"
expect_eq 'with no app on the socket the CLI exits 3' "$RC" 3
expect_eq '... with code not_running' "$(jget "$OUT" "d['error']['code']")" not_running

cli A doctor

# ------------------------------------------------------------ part E ----

section 'E. The test host guards itself'
REFUSED_DIR="$HOME/vz-agentcli-refused-$$"
printf '\n  $ VisualizerControlHost --data-dir ~/vz-agentcli-refused-%s --dashboard-port %s\n' "$$" "$W_DASH"
"$HOST_BIN" --data-dir "$REFUSED_DIR" --dashboard-port "$W_DASH" --peer-port 0 --parent-pid "$$" >"$OUT" 2>"$ERR" &
REFUSED_PID=$!
HOST_PIDS="$HOST_PIDS $REFUSED_PID"
waited=0
while kill -0 "$REFUSED_PID" 2>/dev/null && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
if kill -0 "$REFUSED_PID" 2>/dev/null; then
    kill -TERM "$REFUSED_PID" 2>/dev/null || true
    wait "$REFUSED_PID" 2>/dev/null || true
    RC=running
else
    RC=0
    wait "$REFUSED_PID" 2>/dev/null || RC=$?
fi
sed 's/^/        stderr: /' "$ERR"
printf '        (exit %s)\n' "$RC"
expect_eq 'a data folder under the home folder is refused (exit 2)' "$RC" 2
if [ -e "$REFUSED_DIR" ]; then
    fail 'the refused data folder was created'
    rmdir "$REFUSED_DIR" 2>/dev/null || true
else
    pass '... and nothing was created there'
fi

note 'A host whose parent ends (here a stand-in parent; a harness killed with SIGKILL runs no trap) stops by itself.'
sleep 60 &
STAND_IN=$!
HOST_PIDS="$HOST_PIDS $STAND_IN"
start_host W "$WORK/w" "$W_DASH" 0 "$STAND_IN"
W_PID="$STARTED_PID"
kill -TERM "$STAND_IN" 2>/dev/null || true
wait "$STAND_IN" 2>/dev/null || true
waited=0
while kill -0 "$W_PID" 2>/dev/null && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
if kill -0 "$W_PID" 2>/dev/null; then
    fail 'the host kept running after its parent process ended'
else
    pass 'the host stopped within seconds of its parent process ending'
fi
wait "$W_PID" 2>/dev/null || true
if grep -q 'parent process' "$WORK/host-W.log"; then pass '... and said why'; else fail 'the host did not say why it stopped'; fi

# --------------------------------------------------- secrets and stop ----

section 'No secret in any log or key file'
CHECKED_FILES="$WORK/host-A.log $A_DIR/access-log/events.json $A_DIR/access-keys.json"
[ ! -f "$WORK/host-B.log" ] || CHECKED_FILES="$CHECKED_FILES $WORK/host-B.log $WORK/b/access-log/events.json $WORK/b/access-keys.json"
[ ! -f "$WORK/host-P.log" ] || CHECKED_FILES="$CHECKED_FILES $WORK/host-P.log $WORK/p/access-log/events.json $WORK/p/access-keys.json"
# The secrets are a pattern FILE (grep -F -f), never an argument; an empty
# line would match everything, so only non-empty lines go in.
PATTERNS="$WORK/scratch/secret-patterns.txt"
grep -v '^$' "$SECRETS_FILE" >"$PATTERNS" || true
SECRET_COUNT=$(grep -c . "$PATTERNS" || true)
LEAKS=0
CHECKED=0
for file in $CHECKED_FILES; do
    [ -f "$file" ] || continue
    CHECKED=$((CHECKED + 1))
    if [ "$SECRET_COUNT" -gt 0 ] && grep -qF -f "$PATTERNS" "$file"; then
        fail "a secret appears in ${file#"$WORK/"}"
        LEAKS=$((LEAKS + 1))
    fi
done
if [ "$LEAKS" -eq 0 ] && [ "$SECRET_COUNT" -gt 0 ]; then
    pass "none of the $SECRET_COUNT secrets appears in the $CHECKED host logs, access logs and key files checked"
fi

section 'Host output (lines the hosts printed)'
for name in P A B; do
    [ -f "$WORK/host-$name.log" ] || continue
    printf '  host %s:\n' "$name"
    sed 's/^/        /' "$WORK/host-$name.log"
done

section 'Stop'
cli A quit
[ -z "${B_PID:-}" ] || cli B quit
for pid in $A_PID ${B_PID:-}; do
    wait "$pid" 2>/dev/null || true
done
STILL=""
for port in $TEST_PORTS; do
    if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then STILL="$STILL $port"; fi
done
expect_eq 'nothing is left listening on any test port' "${STILL:-none}" none
if [ -e "$A_DIR/control.sock" ]; then fail 'the control socket was left behind'; else pass 'the control socket is removed on quit'; fi

section 'Summary'
note "non-loopback addresses reached:${REACHED:- none}"
note "non-loopback addresses not reached:${UNREACHED:- none}"
note "PASS $PASSES · FAIL $FAILURES · SKIP $SKIPS · WARN $WARNINGS"
if [ "$FAILURES" -ne 0 ]; then
    printf '%s\n' 'agent-cli harness: FAILED'
    exit 1
fi
printf '%s\n' 'agent-cli harness: all checks passed'
