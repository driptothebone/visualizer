import contextlib
import http.client
import inspect
import io
import json
import os
import plistlib
import shutil
import socket
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from dashboard import server


class DashboardAggregationTests(unittest.TestCase):
    def test_normalizes_only_allowed_peer_addresses(self):
        self.assertEqual(
            server._normalized_peer_state_url("100.64.0.42"),
            "http://100.64.0.42:8077/api/state",
        )
        self.assertIsNone(server._normalized_peer_state_url("parent:9000"))
        self.assertIsNone(server._normalized_peer_state_url("studio.local"))
        self.assertIsNone(server._normalized_peer_state_url("studio.tailnet.ts.net"))
        self.assertIsNone(server._normalized_peer_state_url("169.254.169.254"))
        self.assertIsNone(server._normalized_peer_state_url("8.8.8.8"))
        self.assertIsNone(server._normalized_peer_state_url("https://100.64.0.42"))
        self.assertIsNone(server._normalized_peer_state_url("100.64.0.1@evil.com"))
        self.assertIsNone(server._normalized_peer_state_url("example.com"))
        self.assertIsNone(server._normalized_peer_state_url("10.0.0.42"))
        self.assertIsNone(server._normalized_peer_state_url("172.16.0.42"))
        self.assertIsNone(server._normalized_peer_state_url("192.168.1.42"))

    def test_rejects_peer_snapshots_that_exceed_decoded_bounds(self):
        valid_session = {
            "id": "session",
            "displayName": "Session",
            "activeTools": [],
            "children": [],
        }
        invalid_states = {
            "sessions": {"sessions": [dict(valid_session, id=str(i)) for i in range(65)]},
            "children": {"sessions": [dict(valid_session, children=[{"id": str(i)} for i in range(65)])]},
            "active tools": {"sessions": [dict(valid_session, activeTools=[str(i) for i in range(65)])]},
            "nested children": {"sessions": [dict(valid_session, children=[dict(valid_session, id="child", children=[{"id": str(i)} for i in range(65)])])]},
            "nested active tools": {"sessions": [dict(valid_session, children=[dict(valid_session, id="child", activeTools=[str(i) for i in range(65)])])]},
            "provider entries": {
                "sessions": [],
                "rateLimits": {f"provider-{i}": {} for i in range(17)},
            },
            "long string": {"sessions": [dict(valid_session, displayName="x" * 4097)]},
            "non-finite number": {"sessions": [], "rateLimits": {"claude": {"percent": float("nan")}}},
        }
        for label, state in invalid_states.items():
            with self.subTest(label=label), self.assertRaises(ValueError):
                server._validate_peer_state(state)

    def test_local_state_read_is_byte_bounded_and_semantically_validated(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "state.json"
            state_path.write_text(json.dumps({"sessions": [], "rateLimits": {}}))
            raw, decoded = server._read_local_state(state_path)
            self.assertEqual(decoded["sessions"], [])
            self.assertLess(len(raw), server.MAX_PEER_STATE_BYTES)

            state_path.write_bytes(b"x" * (server.MAX_PEER_STATE_BYTES + 1))
            with self.assertRaises(ValueError):
                server._read_local_state(state_path)

            state_path.write_text(json.dumps({"sessions": "not-an-array"}))
            with self.assertRaises(ValueError):
                server._read_local_state(state_path)

    def test_invalid_peer_snapshot_is_not_forwarded_to_the_browser(self):
        local = {"machineName": "Local", "generatedAt": "local-a", "sessions": []}
        oversized = {
            "machineName": "Peer",
            "generatedAt": "peer-a",
            "sessions": [{"id": str(i), "children": [], "activeTools": []} for i in range(65)],
        }
        combined = server.build_dashboard_payload(
            local,
            {"enabled": True, "address": "100.64.0.42"},
            fetcher=lambda _url: oversized,
            freshness_tracker=server.SnapshotFreshness(),
            fetch_memo=server.PeerFetchMemo(),
        )
        self.assertEqual(combined["peer"]["status"], "unreachable")
        self.assertEqual(len(combined["machines"]), 1)

    def test_peer_fetch_has_a_hard_wall_clock_deadline(self):
        class Clock:
            def __init__(self):
                self.value = 0.0

            def __call__(self):
                self.value += 0.25
                return self.value

        class TricklingSocket:
            def settimeout(self, _timeout):
                pass

            def sendall(self, _data):
                pass

            def recv(self, _size):
                return b"x"

            def close(self):
                pass

        with self.assertRaises(TimeoutError):
            server._fetch_peer_state(
                "http://127.0.0.1:8077/api/state",
                monotonic=Clock(),
                socket_factory=lambda _host, _port, _timeout: TricklingSocket(),
            )

    def test_peer_fetch_accepts_one_bounded_content_length_response(self):
        body = b'{"machineName":"Other Mac","sessions":[]}'
        response = (
            b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
            + str(len(body)).encode("ascii")
            + b"\r\nConnection: close\r\n\r\n"
            + body
        )

        class ResponseSocket:
            def __init__(self):
                self.chunks = [response[:23], response[23:], b""]

            def settimeout(self, _timeout):
                pass

            def sendall(self, _data):
                pass

            def recv(self, _size):
                return self.chunks.pop(0)

            def close(self):
                pass

        decoded = server._fetch_peer_state(
            "http://127.0.0.1:8077/api/state",
            monotonic=lambda: 0.0,
            socket_factory=lambda _host, _port, _timeout: ResponseSocket(),
        )
        self.assertEqual(decoded["machineName"], "Other Mac")
        self.assertEqual(decoded["sessions"], [])

    def test_reads_visualizer_peer_preferences_without_credentials(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "prefs.plist"
            path.write_bytes(plistlib.dumps({
                "peerStateEnabled": True,
                "peerStateAddress": "parent",
                "unrelatedSecret": "do-not-export",
            }))
            self.assertEqual(
                server._read_peer_preferences(path),
                {"enabled": True, "address": "parent"},
            )

    def test_keeps_each_machine_state_separate_in_combined_payload(self):
        local = {
            "machineName": "Office Mac",
            "generatedAt": "2026-08-09T10:00:00Z",
            "sessions": [{"id": "local-1", "provider": "hermes"}],
            "weekly": {"hermes": {"tokens": 12}},
        }
        # A Linux collector reports its own hostname (#220).
        remote = {
            "machineName": "Parent",
            "platform": "linux",
            "generatedAt": "2026-08-09T10:00:01Z",
            "sessions": [{"id": "remote-1", "provider": "claude"}],
            "weekly": {"claude": {"tokens": 34}},
        }
        seen = []

        def fetcher(url):
            seen.append(url)
            return remote

        combined = server.build_dashboard_payload(
            local,
            {"enabled": True, "address": "100.64.0.42"},
            fetcher=fetcher,
            fetch_memo=server.PeerFetchMemo(),
        )

        # s113: the peer's own Visualizer listener (:8078) is preferred.
        self.assertEqual(seen, ["http://100.64.0.42:8078/api/state"])
        self.assertEqual([m["name"] for m in combined["machines"]], ["Office Mac", "Parent"])
        self.assertEqual(combined["machines"][0]["state"]["sessions"][0]["id"], "local-1")
        self.assertEqual(combined["machines"][1]["state"]["sessions"][0]["id"], "remote-1")
        self.assertEqual(combined["machines"][0]["state"]["weekly"]["hermes"]["tokens"], 12)
        self.assertEqual(combined["machines"][1]["state"]["weekly"]["claude"]["tokens"], 34)
        self.assertNotIn("sessions", combined)

    def test_peer_machine_name_never_falls_back_to_configured_address(self):
        local = {"machineName": "Local", "generatedAt": "local-a", "sessions": []}
        remote = {"generatedAt": "peer-a", "sessions": []}
        combined = server.build_dashboard_payload(
            local,
            {"enabled": True, "address": "100.64.0.42"},
            fetcher=lambda _url: remote,
            freshness_tracker=server.SnapshotFreshness(),
            fetch_memo=server.PeerFetchMemo(),
        )
        self.assertEqual(combined["machines"][1]["name"], "Other machine")
        self.assertNotIn("100.64.0.42", json.dumps(combined))

    def test_peer_is_named_by_the_other_machines_rule(self):
        # #220 (#138's rule, as PeerState.reportedMachineLabel): a Mac peer's
        # fixed wire name is never shown; only a Linux collector's hostname is.
        local = {"machineName": "Local", "generatedAt": "local-a", "sessions": []}

        def shown(remote):
            combined = server.build_dashboard_payload(
                local,
                {"enabled": True, "address": "100.64.0.42"},
                fetcher=lambda _url: dict(remote, generatedAt="peer-a", sessions=[]),
                freshness_tracker=server.SnapshotFreshness(),
                fetch_memo=server.PeerFetchMemo(),
            )
            self.assertEqual(combined["peer"]["status"], "live")
            return combined["machines"][1]["name"]

        self.assertEqual(shown({"machineName": "Other Mac"}), "Other machine", "a Mac's wire name")
        self.assertEqual(shown({"machineName": "Studio"}), "Other machine", "a Mac never names itself")
        self.assertEqual(shown({"machineName": "Studio", "platform": "macos"}), "Other machine")
        self.assertEqual(shown({"machineName": "build-box", "platform": "linux"}), "build-box")
        self.assertEqual(shown({"machineName": "  build-box  ", "platform": "linux"}), "build-box")
        self.assertEqual(shown({"machineName": "b" * 40, "platform": "linux"}), "b" * 32)
        for placeholder in ["Other Mac", "This Mac", "Other machine", "Other machines", "", "   "]:
            self.assertEqual(shown({"machineName": placeholder, "platform": "linux"}), "Other machine", placeholder)
        for unsafe in ["box\nname", "box\x07", "srv/accounts/box", 7, None]:
            self.assertEqual(shown({"machineName": unsafe, "platform": "linux"}), "Other machine", repr(unsafe))
        self.assertEqual(shown({"platform": "linux"}), "Other machine")
        self.assertNotIn("Other Mac", Path(server.__file__).read_text().split("def build_dashboard_payload", 1)[1]
                         .split("def _peer_is_allowed", 1)[0], "the payload never names a machine \"Other Mac\"")

    def test_peer_snapshot_must_keep_advancing_to_remain_live(self):
        now = [0.0]
        tracker = server.SnapshotFreshness(
            stale_after=180.0,
            monotonic=lambda: now[0],
        )
        key = "http://100.64.0.42:8077/api/state"
        first = {"generatedAt": "marker-a"}
        self.assertEqual(tracker.observe(key, first), "live")
        now[0] = 179.0
        self.assertEqual(tracker.observe(key, first), "live")
        now[0] = 181.0
        self.assertEqual(tracker.observe(key, first), "stale")
        self.assertEqual(tracker.observe(key, {}), "stale")
        self.assertEqual(tracker.observe(key, {"generatedAt": "marker-b"}), "live")

    def test_local_snapshot_must_advance_or_leave_the_machine_lanes(self):
        now = [0.0]
        tracker = server.SnapshotFreshness(
            stale_after=180.0,
            monotonic=lambda: now[0],
        )
        local = {"machineName": "Local", "generatedAt": "local-a", "sessions": [{"id": "working"}]}
        first = server.build_dashboard_payload(local, local_freshness_tracker=tracker)
        self.assertEqual(first["local"]["status"], "live")
        self.assertEqual(len(first["machines"]), 1)
        now[0] = 181.0
        stale = server.build_dashboard_payload(local, local_freshness_tracker=tracker)
        self.assertEqual(stale["local"]["status"], "stale")
        self.assertEqual(stale["machines"], [])

    def test_host_header_rejects_dns_rebinding_origins(self):
        self.assertTrue(server._allowed_request_host("localhost:8077", 8077))
        self.assertTrue(server._allowed_request_host("127.0.0.1:8077", 8077))
        self.assertTrue(server._allowed_request_host("100.64.0.42:8077", 8077))
        self.assertTrue(server._allowed_request_host("[fd7a:115c:a1e0::1]:8077", 8077))
        self.assertFalse(server._allowed_request_host("attacker.example:8077", 8077))
        self.assertFalse(server._allowed_request_host("192.168.1.5:8077", 8077))
        self.assertFalse(server._allowed_request_host("100.64.0.42:9000", 8077))
        self.assertFalse(server._allowed_request_host("127.0.0.1@attacker.example:8077", 8077))

    def test_stale_peer_snapshot_is_not_rendered_as_a_machine_lane(self):
        now = [0.0]
        tracker = server.SnapshotFreshness(
            stale_after=180.0,
            monotonic=lambda: now[0],
        )
        local = {"machineName": "Local", "generatedAt": "local-a", "sessions": []}
        remote = {"machineName": "Peer", "generatedAt": "peer-a", "sessions": []}
        preferences = {"enabled": True, "address": "100.64.0.42"}
        first = server.build_dashboard_payload(
            local, preferences, fetcher=lambda _url: remote, freshness_tracker=tracker,
            fetch_memo=server.PeerFetchMemo(),
        )
        self.assertEqual(len(first["machines"]), 2)
        now[0] = 181.0
        stale = server.build_dashboard_payload(
            local, preferences, fetcher=lambda _url: remote, freshness_tracker=tracker,
            fetch_memo=server.PeerFetchMemo(),
        )
        self.assertEqual(len(stale["machines"]), 1)
        self.assertEqual(stale["peer"]["status"], "stale")

    def test_peer_failure_keeps_local_dashboard_available(self):
        local = {"machineName": "Office Mac", "generatedAt": "local-peer-failure", "sessions": []}

        def failing_fetcher(_):
            raise TimeoutError("timed out")

        combined = server.build_dashboard_payload(
            local,
            {"enabled": True, "address": "100.64.0.42"},
            fetcher=failing_fetcher,
            fetch_memo=server.PeerFetchMemo(),
        )

        self.assertEqual(len(combined["machines"]), 1)
        self.assertEqual(combined["machines"][0]["name"], "Office Mac")
        self.assertEqual(combined["peer"]["status"], "unreachable")
        self.assertNotIn("timed out", str(combined))

    def test_peer_port_fallback_rotates_and_backs_off_after_failure(self):
        local = {"machineName": "Office Mac", "generatedAt": "g1", "sessions": []}
        remote = {"machineName": "Peer", "generatedAt": "g2", "sessions": []}
        prefs = {"enabled": True, "address": "100.64.0.42"}
        memo = server.PeerFetchMemo()
        seen = []

        def failing(url):
            seen.append(url)
            raise TimeoutError

        # First attempt dials the peer's own Visualizer listener and fails.
        out = server.build_dashboard_payload(
            local, prefs, fetcher=failing,
            freshness_tracker=server.SnapshotFreshness(),
            fetch_memo=memo, monotonic=lambda: 0.0,
        )
        self.assertEqual(out["peer"]["status"], "unreachable")
        self.assertEqual(seen, ["http://100.64.0.42:8078/api/state"])

        # Inside the backoff window no new fetch happens at all — a dead peer
        # must not make every dashboard poll hang on a doomed connect.
        out = server.build_dashboard_payload(
            local, prefs, fetcher=failing,
            freshness_tracker=server.SnapshotFreshness(),
            fetch_memo=memo, monotonic=lambda: 1.0,
        )
        self.assertEqual(out["peer"]["status"], "unreachable")
        self.assertEqual(len(seen), 1)

        # After the backoff the OTHER candidate (legacy dashboard) is tried.
        def succeeding(url):
            seen.append(url)
            return remote

        out = server.build_dashboard_payload(
            local, prefs, fetcher=succeeding,
            freshness_tracker=server.SnapshotFreshness(),
            fetch_memo=memo, monotonic=lambda: 30.0,
        )
        self.assertEqual(out["peer"]["status"], "live")
        self.assertEqual(seen[-1], "http://100.64.0.42:8077/api/state")

        # An explicit port pins a single candidate; garbage yields none.
        self.assertEqual(
            server._peer_state_url_candidates("100.64.0.42:9000"),
            ["http://100.64.0.42:9000/api/state"],
        )
        self.assertEqual(server._peer_state_url_candidates("not an address"), [])

    def test_dashboard_targets_combined_machine_state(self):
        html = (Path(__file__).parent / "index.html").read_text()
        self.assertIn("/api/dashboard-state", html)
        self.assertIn('id="machineTabs"', html)
        self.assertIn("Show completed agents", html)
        self.assertIn("window.isStale", html)
        self.assertIn("window.isStale !== false", html)
        # Weekly is reset-only: browser time can advance an already-known window to zero.
        self.assertIn("Date.parse(window.resetsAt)", html)
        self.assertIn("return reset <= Date.now() ? 0 : percent", html)
        self.assertIn('machineStatus !== "live"', html)
        # Raw values enter only the explicit historical channel, never a live fill.
        self.assertIn("percentage: window.reportedPercent", html)
        self.assertIn("currentUnknown: true", html)
        self.assertIn("const percent = clamp(rawPercent)", html)
        self.assertIn("Usage stays separated by machine", html)
        # Current source diagnostics deliberately expose only these two fixed
        # labels, never arbitrary source text. Runtime coverage lives in
        # test_adapter_quota.mjs (known labels visible; unknown values withheld).
        self.assertIn('["Hermes Codex account API", "Codex CLI rollout"].includes(limits.weeklySource)', html)

    def test_provider_lanes_are_evidence_driven_not_session_driven(self):
        # F-098: a Mac running no Codex sessions still holds a Codex quota
        # window, and the page must show that provider anyway. The roster is
        # the union of session rows, providerCounts, and rateLimits windows —
        # nothing provider-shaped may be derived from session rows alone.
        html = (Path(__file__).parent / "index.html").read_text()
        self.assertIn("function providerRoster(machine)", html)
        self.assertIn("state.providerCounts", html)
        self.assertIn("state.rateLimits", html)
        self.assertIn("providerRoster(machine)", html)
        self.assertIn("visibleMachines().flatMap(providerRoster)", html)
        self.assertIn("no live sessions", html)
        self.assertIn("lane-empty", html)
        # The old session-only derivations must be gone.
        self.assertNotIn(
            "machineSessions(machine).map(session => providerKey(session.provider)))].sort", html
        )

    def test_opencode_is_a_first_class_provider_lane_in_the_dashboard(self):
        # OpenCode provider lane (lane B): opencode is a first-class fourth
        # provider — display name, identity mark, dropdown, lanes, panel — while
        # the roster stays EVIDENCE-DRIVEN: the ordered list is display order
        # only and never grants a lane by itself.
        html = (Path(__file__).parent / "index.html").read_text()
        self.assertIn('opencode: {label: "OpenCode", mark: "O", accent: "opencode"}', html)
        self.assertIn('const PROVIDER_ORDER = ["claude", "codex", "hermes", "opencode"];', html)
        self.assertNotIn('const PROVIDER_ORDER = ["claude", "codex", "hermes"];', html)
        # The provider list appears exactly once in the page — as display order.
        self.assertEqual(html.count('"claude", "codex", "hermes", "opencode"'), 1)
        # Identity-mark styling and the accent class it renders. The provider
        # hues sit outside the operational/severity channels and mirror the
        # app's own marks (OperationalStyle.swift: claudeMark purple, codexMark
        # brown; hermes indigo), with opencode on the new teal.
        self.assertIn(".provider-mark.opencode { color: var(--teal);", html)
        self.assertIn('.provider-mark[class~="claude"] { color: var(--purple);', html)
        self.assertIn(".provider-mark.codex { color: var(--brown);", html)
        self.assertIn('.provider-mark[class~="hermes"] { color: var(--indigo);', html)
        self.assertIn('class="provider-mark ${escapeHTML(providerAccent(provider))}"', html)
        # The dropdown and the lane headers render the display label, not the key.
        self.assertIn("escapeHTML(providerLabel(provider))", html)
        self.assertIn("escapeHTML(lane.label)", html)
        # Quota providers are Claude, Codex, GLM and Kimi. OpenCode and Hermes
        # are activity sources only and must never acquire subscription rows.
        self.assertIn('const QUOTA_PROVIDERS = ["claude", "codex", "glm", "kimi"];', html)
        # Round 2: the loop walks QUOTA_PROVIDERS in the saved provider order.
        self.assertIn("for (const provider of quotaProviders())", html)
        self.assertIn("[...QUOTA_PROVIDERS].sort(", html)
        self.assertIn("QUOTA_PROVIDERS.includes(evidence.provider)", html)
        self.assertIn("no live session rows and no quota windows", html)

    def test_opencode_evidence_survives_server_validation_in_both_shapes(self):
        # An opencode session row, and an opencode providerCounts entry with no
        # rows at all, must both reach the browser payload unchanged: the roster
        # and the lanes are derived from exactly this evidence client-side.
        row_only = {
            "machineName": "Office Mac",
            "generatedAt": "opencode-row-only",
            "sessions": [{
                "id": "oc-1",
                "provider": "opencode",
                "displayName": "opencode",
                "children": [],
                "activeTools": [],
            }],
            "providerCounts": {},
        }
        count_only = {
            "machineName": "Office Mac",
            "generatedAt": "opencode-count-only",
            "sessions": [],
            "providerCounts": {"opencode": {"active": 0, "total": 3}},
            "rateLimits": {},
        }
        for label, state in (("row-only", row_only), ("count-only", count_only)):
            with self.subTest(shape=label):
                payload = server.build_dashboard_payload(
                    state, local_freshness_tracker=server.SnapshotFreshness()
                )
                self.assertEqual(len(payload["machines"]), 1)
                forwarded = payload["machines"][0]["state"]
                self.assertIn("opencode", json.dumps(forwarded))
                self.assertEqual(forwarded["providerCounts"], state["providerCounts"])
                self.assertEqual(
                    [session.get("provider") for session in forwarded["sessions"]],
                    [session.get("provider") for session in state["sessions"]],
                )
        # The same evidence travelling over the peer lane is not dropped either.
        peer = server.build_dashboard_payload(
            {"machineName": "Local", "generatedAt": "local-1", "sessions": []},
            {"enabled": True, "address": "100.64.0.42"},
            fetcher=lambda _url: count_only,
            freshness_tracker=server.SnapshotFreshness(),
            fetch_memo=server.PeerFetchMemo(),
        )
        self.assertEqual(peer["peer"]["status"], "live")
        self.assertEqual([machine["origin"] for machine in peer["machines"]], ["local", "peer"])
        self.assertEqual(peer["machines"][1]["state"]["providerCounts"]["opencode"]["total"], 3)
        self.assertEqual(peer["machines"][1]["state"]["rateLimits"], {})

    def test_capacity_connector_rows_are_actually_rendered(self):
        # The app decides WHETHER a connector percentage may be drawn and exports
        # that answer; the page may only display it. The rows must be interpolated
        # into the limits-first overview — a renderer that is defined and never
        # called renders nothing — and must read withheld values with
        # `numeric`, because `Number(null)` is 0 and would turn a value the
        # producer withheld into a real 0% and a fabricated 0/0 credit triple.
        html = (Path(__file__).parent / "index.html").read_text()
        self.assertIn("function renderLimitsOverview()", html)
        self.assertIn("${renderCapacity(object(card.capacity))}", html)
        self.assertIn('id="limitsOverview" aria-label="Provider limits"', html)
        self.assertIn("const percent = numeric(item.usedPercent);", html)
        self.assertIn("const creditTotal = numeric(item.creditTotal);", html)
        self.assertIn("const creditRemaining = numeric(item.creditRemaining);", html)
        self.assertNotIn("Number.isFinite(Number(item.", html)
        # The decided answer is required; stale/withheld windows are omitted
        # rather than becoming a warning row or a derived zero.
        self.assertIn("item.rendersPercent === true && numeric(item.usedPercent) !== null", html)
        self.assertIn('item.isStale !== true', html)

    def test_standard_theme_is_an_opt_in_skin_beside_retro(self):
        # Issue #28: a Standard (macOS-look) skin the viewer picks; Retro stays
        # the default and the choice persists in this browser only.
        html = (Path(__file__).parent / "index.html").read_text(encoding="utf-8")
        self.assertIn('<html lang="en">', html, "no theme is baked into the page: Retro is the default")
        self.assertIn('<select id="themePicker" aria-label="Theme"><option value="retro">Retro CRT</option>'
                      '<option value="standard">Standard</option></select>', html)
        boot = html[html.index('<script id="themeBoot">'):]
        boot = boot[:boot.index("</script>")]
        self.assertLess(html.index('<script id="themeBoot">'), html.index("<body>"),
                        "the theme is applied in <head>, before the first paint")
        self.assertIn('var KEY = "visualizer.webTheme";', boot)
        self.assertIn('return "retro"', boot, "an unknown or unreadable choice falls back to Retro")
        self.assertIn("localStorage.setItem(KEY, theme)", boot)
        # Standard redefines every color channel for light AND dark, so no Retro
        # neon hue leaks into it; the accent is the chrome token, not a status.
        light = html[html.index('html[data-theme="standard"] {'):]
        light = light[:light.index("\n}")]
        dark_start = html.index('@media (prefers-color-scheme: dark) {\n  html[data-theme="standard"] {')
        dark = html[dark_start:html.index("\n  }", dark_start)]
        for token in ("--bg", "--panel", "--text", "--blue", "--cyan", "--green", "--yellow",
                      "--orange", "--red", "--gold", "--purple", "--chrome"):
            self.assertIn(f"  {token}:", light, f"Standard light defines {token}")
            self.assertIn(f"    {token}:", dark, f"Standard dark defines {token}")
        self.assertIn("--pixel: var(--sans);", light, "Standard never uses the pixel font")
        self.assertIn('html[data-theme="standard"] body::after', html, "the CRT scanlines are switched off")

    def test_screenshot_workflow_is_manual_only_and_matches_the_local_script(self):
        # The screenshot comparison is manual regardless of other workflows.
        repo = Path(__file__).resolve().parent.parent
        path = repo / ".github" / "workflows" / "dashboard-screenshots.yml"
        self.assertTrue(path.is_file(), "the screenshot workflow ships")
        workflow = path.read_text(encoding="utf-8")
        script = (repo / "scripts" / "dashboard_screenshots.sh").read_text(encoding="utf-8")
        triggers = workflow.split("\non:\n", 1)[1].split("\npermissions:", 1)[0].rstrip()
        self.assertRegex(triggers, r"\A  workflow_dispatch:(?:\n(?:    [^\n]*|[ \t]*))*\Z",
                         "workflow_dispatch must be the only trigger")
        self.assertNotIn("secrets.", workflow)
        self.assertIn("permissions:\n  contents: read", workflow)
        image = script.split('IMAGE="', 1)[1].split('"', 1)[0]
        self.assertIn("@sha256:", image, "the container is pinned by digest")
        self.assertIn(f"image: {image}", workflow)
        version = script.split('PLAYWRIGHT_VERSION="', 1)[1].split('"', 1)[0]
        self.assertIn(f"playwright:v{version}-", image, "the npm package matches the image's browser")
        self.assertIn("bash scripts/dashboard_screenshots.sh", workflow)
        for uses in [line.split("uses: ", 1)[1] for line in workflow.splitlines() if "uses: " in line]:
            self.assertRegex(uses, r"@[0-9a-f]{40}\b", "actions are pinned to a commit")
        baselines = sorted(p.name for p in (repo / "Tests" / "Fixtures" / "dashboard-screenshots").glob("*.png"))
        self.assertEqual(baselines, sorted(f"{theme}-{width}.png" for theme in ("retro", "standard-light", "standard-dark")
                                           for width in ("desktop", "phone", "phone-drilldown", "phone-separate")))
        self.assertIn("node dashboard/test_drilldown_browser.mjs", script,
                      "screenshot checks also assert 320/390px geometry rather than hiding clipped content")
        allowlist = (repo / "scripts" / "release-allowlist.txt").read_text(encoding="utf-8").splitlines()
        for path in (".github/workflows/dashboard-screenshots.yml", "scripts/dashboard_screenshots.sh",
                     "scripts/dashboard_screenshots.mjs"):
            self.assertIn(path, allowlist, f"{path} is in the public export")

    def test_explicit_operational_state_controls_web_availability(self):
        html = (Path(__file__).parent / "index.html").read_text()
        self.assertIn("function sessionIsAvailable(session)", html)
        self.assertNotIn('state === "free" || session.status === "available"', html)
        self.assertNotIn('stateOf(session) === "free" || session.status === "available"', html)


class _QuietDashboardHandler(server.DashboardHandler):
    """The real handler with only the access-log sink muted.

    Every route, allowlist check and status code is the production one; the
    suite would otherwise print a line per request. `log_message` itself is
    covered directly by BlobWorldEmbedTests on the unmodified class.
    """

    def log_message(self, format, *args):
        pass


class _LoopbackHandlerTestCase(unittest.TestCase):
    """Real HTTP against the real handler, bound to 127.0.0.1:0 only.

    Nothing here touches the live dashboard service, the real state export, or
    the real usage summary: both module paths are repointed at temp files.
    """

    def setUp(self):
        self._tmp = Path(tempfile.mkdtemp(prefix="dashboard-handler-test-"))
        self.addCleanup(shutil.rmtree, self._tmp, True)
        self.state_path = self._tmp / "state.json"
        self.write_state({"schemaVersion": 1, "machineName": "Office Mac",
                          "generatedAt": "2026-09-20T09:00:00Z", "sessions": []})
        self._restore(server, "STATE_PATH", self.state_path)
        self._restore(server, "USAGE_STATE_PATH", self._tmp / "usage-summary.json")
        self._restore(server, "USAGE_HISTORY_PATH", self._tmp / "usage-history.json")
        self._restore(server, "PREFERENCES_PATH", self._tmp / "prefs.plist")
        # Never read the owner's real app preferences: with peer pairing on,
        # /api/dashboard-state would fetch the live other Mac mid-test.
        self._restore(server, "_read_peer_preferences",
                      lambda path=None: {"enabled": False, "address": ""})
        self._httpd = server.ThreadingHTTPServer(("127.0.0.1", 0), _QuietDashboardHandler)
        self._httpd.daemon_threads = True
        thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 5)
        self.addCleanup(self._httpd.server_close)
        self.addCleanup(self._httpd.shutdown)
        self.port = self._httpd.server_address[1]

    def _restore(self, module, attribute, value):
        self.addCleanup(setattr, module, attribute, getattr(module, attribute))
        setattr(module, attribute, value)

    def _swap(self, module, attribute, value):
        """Replace a module attribute and restore the PREVIOUS value on exit."""
        original = getattr(module, attribute)
        self.addCleanup(setattr, module, attribute, original)
        setattr(module, attribute, value)

    def write_state(self, state):
        self.state_path.write_text(json.dumps(state), encoding="utf-8")

    def request(self, method, path, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        try:
            connection.request(method, path, headers=headers or {})
            response = connection.getresponse()
            headers = {name.lower(): value for name, value in response.getheaders()}
            return response.status, headers, response.read()
        finally:
            connection.close()

    def get(self, path):
        return self.request("GET", path)

    def head(self, path):
        return self.request("HEAD", path)

    def raw_request(self, request_bytes):
        """Send bytes verbatim and return the raw response.

        `http.client` cannot express two `Host` headers or a control character
        in the request target, and both are wire shapes this handler has to
        answer — a malformed request must still get a status line.
        """
        with socket.create_connection(("127.0.0.1", self.port), timeout=10) as connection:
            connection.sendall(request_bytes)
            chunks = []
            while True:
                data = connection.recv(4096)
                if not data:
                    break
                chunks.append(data)
        return b"".join(chunks)

    def raw_status(self, request_bytes):
        """The status code of a raw exchange, or None when no status line came."""
        head = self.raw_request(request_bytes).split(b"\r\n", 1)[0]
        if not head.startswith(b"HTTP/"):
            return None
        parts = head.split(b" ")
        return int(parts[1]) if len(parts) > 1 else None

    def raw_request_line(self, path, host):
        return (
            f"GET {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n"
        ).encode("utf-8", "surrogateescape")


class BlobWorldEmbedTests(_LoopbackHandlerTestCase):
    """Route A: the dashboard serves the real BlobWorldWeb scene at :8077.

    Static assets stay confined to a resolved web root (no traversal, no
    symlink escape, no listings, bounded file size) and the /state feed is
    always derived from the LOCAL export only, so a peer's dashboard poll can
    never create an A<->B echo loop.
    """

    def setUp(self):
        super().setUp()
        self._web_root = Path(tempfile.mkdtemp(prefix="blobworld-test-"))
        (self._web_root / "index.html").write_text("<html>blob index</html>", encoding="utf-8")
        (self._web_root / "main.js").write_text("console.log('main');", encoding="utf-8")
        (self._web_root / "sub").mkdir()
        (self._web_root / "sub" / "scene.js").write_text("scene", encoding="utf-8")
        (self._web_root / "README.md").write_text("docs", encoding="utf-8")
        (self._web_root / "weird.bin").write_bytes(b"\x00\x01")
        (self._web_root / "big.js").write_bytes(b"x" * (server.BLOB_WORLD_MAX_FILE_BYTES + 1))
        self._outside = Path(tempfile.mkdtemp(prefix="blobworld-outside-"))
        (self._outside / "secret.txt").write_text("secret", encoding="utf-8")
        (self._web_root / "escape").symlink_to(self._outside, target_is_directory=True)

        self.addCleanup(shutil.rmtree, self._web_root, True)
        self.addCleanup(shutil.rmtree, self._outside, True)
        # The module-level override is the deployment/test seam; an ambient env
        # override from the shell must not decide what these tests exercise.
        self._swap(server, "BLOB_WORLD_WEB_ROOT", self._web_root)
        previous_env = os.environ.pop("VISUALIZER_BLOB_WORLD_DIR", None)
        if previous_env is not None:
            self.addCleanup(os.environ.__setitem__, "VISUALIZER_BLOB_WORLD_DIR", previous_env)

    def _no_web_root_anywhere(self):
        self._swap(server, "_blob_world_root_candidates", lambda: iter(()))

    def test_web_root_override_is_honoured(self):
        resolved = server.blob_world_web_root()
        self.assertIsNotNone(resolved)
        self.assertEqual(resolved.resolve(), self._web_root.resolve())

    def test_web_root_override_without_scene_entry_falls_through(self):
        # An override pointing at a folder with no index.html must not win and
        # must not fail the request: resolution falls through to the next
        # candidate, which carries the scene entry point.
        empty = Path(tempfile.mkdtemp(prefix="blobworld-empty-"))
        self.addCleanup(shutil.rmtree, empty, True)
        server.BLOB_WORLD_WEB_ROOT = empty
        os.environ["VISUALIZER_BLOB_WORLD_DIR"] = str(empty)

        resolved = server.blob_world_web_root()
        self.assertIsNotNone(resolved, "a scene-less override must fall through, not 500")
        self.assertNotEqual(resolved.resolve(), empty.resolve())
        self.assertTrue((resolved / "index.html").is_file())
        # And the request that lands on the fall-through root really serves it.
        self.assertEqual(self.get("/blobworld")[0], 200)

    def test_web_root_resolves_the_deployed_copy_layout(self):
        # The :8077 service runs a COPY of dashboard/ at
        # ~/Tools/visualizer-dashboard (AGENTS.md), so a BlobWorldWeb folder
        # BESIDE server.py must win over the in-repo path — that is the whole
        # reason the deploy scripts carry the folder. Simulated by repointing
        # the module's __file__ at a fake deployed server.py.
        deployed = Path(tempfile.mkdtemp(prefix="blobworld-deployed-"))
        self.addCleanup(shutil.rmtree, deployed, True)
        (deployed / "BlobWorldWeb").mkdir()
        (deployed / "BlobWorldWeb" / "index.html").write_text("deployed index", encoding="utf-8")

        self._swap(server, "BLOB_WORLD_WEB_ROOT", None)
        os.environ.pop("VISUALIZER_BLOB_WORLD_DIR", None)
        self._swap(server, "__file__", str(deployed / "server.py"))

        self.assertEqual(
            server.blob_world_web_root().resolve(),
            (deployed / "BlobWorldWeb").resolve(),
        )
        self.assertEqual(server.blob_world_static_payload("/blobworld")[0], b"deployed index")

    def test_missing_web_root_answers_404_not_500(self):
        # Only the resolution seam is stubbed here: there is no hermetic way to
        # remove the in-repo BlobWorldWeb folder. The documented contract is a
        # 404, never a traceback, when no candidate carries index.html.
        self._no_web_root_anywhere()
        self.assertIsNone(server.blob_world_web_root())
        self.assertEqual(server.blob_world_static_payload("/blobworld"), 404)
        self.assertEqual(self.get("/blobworld/")[0], 404)
        self.assertEqual(self.head("/blobworld/")[0], 404)

    def test_bare_and_slash_route_serve_the_scene_entry(self):
        for route in ("/blobworld", "/blobworld/"):
            with self.subTest(route=route):
                payload = server.blob_world_static_payload(route)
                self.assertIsInstance(payload, tuple)
                body, content_type = payload
                self.assertIn(b"blob index", body)
                self.assertEqual(content_type, "text/html; charset=utf-8")

    def test_subpath_with_query_string_resolves_and_ignores_the_query(self):
        # The scene cache-busters module URLs (?v=16bit-blob-61); the query must
        # not become part of the filename.
        payload = server.blob_world_static_payload("/blobworld/sub/scene.js?v=16bit-blob-61")
        self.assertEqual(payload, (b"scene", "application/javascript; charset=utf-8"))
        status, headers, body = self.get("/blobworld/sub/scene.js?v=16bit-blob-61")
        self.assertEqual(status, 200)
        self.assertEqual(body, b"scene")
        self.assertEqual(headers["content-type"], "application/javascript; charset=utf-8")

    def test_unknown_route_and_missing_file_are_404(self):
        for route in ("/", "/index.html", "/api/state", "/api/usage",
                      "/blobworld/nope.js", "/blobworldx"):
            with self.subTest(route=route):
                self.assertEqual(server.blob_world_static_payload(route), 404)
        # Traversal is refused as 403, never silently downgraded to 404.
        self.assertEqual(server.blob_world_static_payload("/blobworld/../secret"), 403)

    def test_rejects_traversal_segments(self):
        for route in ("/blobworld/../secret.txt",
                      "/blobworld/../secret",
                      "/blobworld/sub/../../secret.txt",
                      "/blobworld/.."):
            with self.subTest(route=route):
                self.assertEqual(server.blob_world_static_payload(route), 403)

    def test_rejects_symlink_escape_out_of_the_web_root(self):
        self.assertEqual(server.blob_world_static_payload("/blobworld/escape/secret.txt"), 403)
        self.assertEqual(server.blob_world_static_payload("/blobworld/escape"), 403)

    def test_percent_encoded_slash_is_not_decoded(self):
        # A percent-encoded slash is never decoded before resolution, so it can
        # only name a literal file INSIDE the web root (404 here) — it is never
        # an escape that reaches the outside secret.
        for route in ("/blobworld/..%2fsecret.txt", "/blobworld/..%2f..%2fsecret.txt",
                      "/blobworld/sub%2fscene.js"):
            with self.subTest(route=route):
                self.assertEqual(server.blob_world_static_payload(route), 404)
                status, _headers, body = self.get(route)
                self.assertEqual(status, 404)
                self.assertNotIn(b"secret", body)

    def test_directory_is_never_listed(self):
        self.assertEqual(server.blob_world_static_payload("/blobworld/sub"), 404)
        self.assertEqual(server.blob_world_static_payload("/blobworld/sub/"), 404)
        self.assertNotIn(b"scene.js", self.get("/blobworld/sub/")[2])

    def test_rejects_oversized_file(self):
        self.assertEqual(server.blob_world_static_payload("/blobworld/big.js"), 413)
        self.assertEqual(server.BLOB_WORLD_MAX_FILE_BYTES, 8 * 1024 * 1024)
        self.assertEqual(self.get("/blobworld/big.js")[0], 413)

    def test_content_type_comes_from_an_explicit_allowlist(self):
        allowed = {
            "/blobworld/index.html": "text/html; charset=utf-8",
            "/blobworld/main.js": "application/javascript; charset=utf-8",
            "/blobworld/README.md": "text/plain; charset=utf-8",
        }
        for route, expected in allowed.items():
            with self.subTest(route=route):
                self.assertEqual(server.blob_world_static_payload(route)[1], expected)
        # An unknown extension is served as opaque bytes, never guessed.
        self.assertEqual(
            server.blob_world_static_payload("/blobworld/weird.bin"),
            (b"\x00\x01", "application/octet-stream"),
        )

    def test_blob_state_is_local_only_and_augmented(self):
        local_state = {
            "schemaVersion": 1,
            "generatedAt": "2099-01-01T00:00:00Z",
            "sessions": [{"id": "local-1"}],
        }
        parsed = json.loads(server._blob_world_state_bytes(local_state))
        self.assertEqual(parsed["sessions"], [{"id": "local-1"}])
        self.assertFalse(parsed["stale"])
        self.assertFalse(parsed["schemaTooNew"])
        # No peer splice: a peer's rows/keys must never appear in this feed.
        self.assertNotIn("machines", parsed)
        self.assertNotIn("peer", parsed)
        self.assertNotIn("local", parsed)

    def test_blob_state_is_stale_when_marker_missing_old_or_unparseable(self):
        now = time.time()
        fresh = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 5))
        boundary = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 29))
        old = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 120))
        self.assertFalse(server._blob_state_is_stale(fresh))
        self.assertFalse(server._blob_state_is_stale(boundary))
        self.assertTrue(server._blob_state_is_stale(old))
        self.assertTrue(server._blob_state_is_stale(""))
        self.assertTrue(server._blob_state_is_stale("   "))
        self.assertTrue(server._blob_state_is_stale("not-a-date"))
        self.assertTrue(server._blob_state_is_stale(None))
        self.assertEqual(server._parse_iso8601("2026-09-19T10:00:00Z"),
                         server._parse_iso8601("2026-09-19T10:00:00+00:00"))
        self.assertIsNone(server._parse_iso8601("nonsense"))

    def test_blob_state_flags_stale_and_schema_too_new_from_the_payload(self):
        old = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 120))
        parsed = json.loads(server._blob_world_state_bytes(
            {"schemaVersion": 2, "generatedAt": old}
        ))
        self.assertTrue(parsed["stale"])
        self.assertTrue(parsed["schemaTooNew"])
        # A missing schemaVersion is not "too new" — the app's own rule is
        # `schemaVersion not in (None, 1)`.
        self.assertFalse(json.loads(server._blob_world_state_bytes({}))["schemaTooNew"])

    def test_do_get_route_table(self):
        # GET / and /index.html are the self-contained page; every documented
        # route answers; nothing outside the documented list is served.
        status, headers, _body = self.get("/")
        self.assertEqual(status, 200)
        self.assertIn("text/html", headers["content-type"])
        for route in ("/index.html", "/api/state", "/api/dashboard-state",
                      "/state", "/blobworld", "/blobworld/"):
            with self.subTest(route=route):
                self.assertEqual(self.get(route)[0], 200)
        for route in ("/server.py", "/../secret", "/api/usage/extra"):
            with self.subTest(route=route):
                self.assertEqual(self.get(route)[0], 404)

    def test_do_get_route_table_confinement_status_codes(self):
        self.assertEqual(self.get("/blobworld/nope.js")[0], 404)
        self.assertEqual(self.get("/blobworld/../secret.txt")[0], 403)
        self.assertEqual(self.get("/blobworld/..%2fsecret.txt")[0], 404)
        self.assertEqual(self.get("/blobworld/escape/secret.txt")[0], 403)
        self.assertEqual(self.get("/blobworld/README.md")[0], 200)
        self.assertEqual(self.get("/blobworld/big.js")[0], 413)

    def test_a_nul_in_a_blob_path_is_a_bounded_refusal_not_a_dead_handler(self):
        # A NUL byte is not a path byte: `Path.resolve()` raises ValueError for
        # one, and an uncaught raise closed the connection with no status line
        # at all. It is answered like every other refusal on this route.
        self.assertEqual(server.blob_world_static_payload("/blobworld/\x00x"), 400)
        status = self.raw_status(
            self.raw_request_line("/blobworld/\x00x", f"127.0.0.1:{self.port}")
        )
        self.assertEqual(status, 400, "the handler answers a malformed path with a status")
        # A NUL that is not in the route prefix is a 404 like any unknown path,
        # and the confinement statuses around it are unchanged.
        self.assertEqual(server.blob_world_static_payload("/\x00x"), 404)
        self.assertEqual(self.get("/blobworld/README.md")[0], 200)
        self.assertEqual(self.get("/blobworld/../secret.txt")[0], 403)

    def test_do_head_route_table(self):
        status, headers, body = self.head("/api/state")
        self.assertEqual(status, 200)
        self.assertEqual(body, b"")
        self.assertGreater(int(headers["content-length"]), 0)
        for route in ("/", "/index.html", "/state", "/blobworld/main.js"):
            with self.subTest(route=route):
                status, headers, body = self.head(route)
                self.assertEqual(status, 200)
                self.assertEqual(body, b"")
                self.assertGreater(int(headers["content-length"]), 0)
        # HEAD /blobworld/ is the embed's availability probe.
        self.assertEqual(self.head("/blobworld/")[0], 200)
        # /api/dashboard-state is GET-only (documented); anything else is 404.
        self.assertEqual(self.head("/api/dashboard-state")[0], 404)
        self.assertEqual(self.head("/blobworld/nope.js")[0], 404)
        self.assertEqual(self.head("/blobworld/../secret.txt")[0], 403)

    def test_get_and_head_serve_the_same_route_list(self):
        # The route table is shared, and keep it in sync with this list.
        get_source = inspect.getsource(server.DashboardHandler.do_GET)
        head_source = inspect.getsource(server.DashboardHandler.do_HEAD)
        for route in ('"/api/state"', '"/api/usage"', '"/state"',
                      "BLOB_WORLD_ROUTE", '"/index.html"'):
            with self.subTest(route=route):
                self.assertIn(route, get_source)
                self.assertIn(route, head_source)
        self.assertIn('"/api/dashboard-state"', get_source)
        self.assertNotIn('"/api/dashboard-state"', head_source)

    def test_title_companion_requires_opt_in_on_all_routes(self):
        import hashlib

        ids = ("12345678-abcd-4234-8234-123456789001", "22345678-abcd-4234-8234-123456789001", "ses_fixtureAlpha123")
        providers = ("claude", "codex", "opencode")
        rows = [dict(id=session_id, provider=provider, role="session", status="working", displayName="Ordinary label")
                for session_id, provider in zip(ids, providers)]
        local = {"schemaVersion": 1, "generatedAt": "2026-01-01T00:00:00Z", "sessions": rows}
        self.write_state(local)
        state_path = Path(server.STATE_PATH)
        companion = state_path.with_name("dashboard-titles") / "state-t3-titles.json"
        companion.parent.mkdir(mode=0o700)
        titles = [dict(id=row["id"], provider=row["provider"], title=f"Exact {row['provider']} — & <review>") for row in rows]
        companion.write_text(json.dumps(dict(stateSHA256=hashlib.sha256(state_path.read_bytes()).hexdigest(), titles=titles)))

        def names(path):
            status, _, body = self.request("GET", path)
            self.assertEqual(status, 200)
            response = json.loads(body)
            if path == "/api/dashboard-state":
                response = next(machine["state"] for machine in response["machines"] if machine["origin"] == "local")
            return [row["displayName"] for row in response["sessions"]]

        exact = [entry["title"] for entry in titles]
        generic = ["Claude session", "Codex session", "OpenCode session"]
        for sharing in (False, True, False):
            with patch.object(server, "_peer_share_session_names", return_value=sharing):
                for path in ("/api/state", "/api/dashboard-state", "/state"):
                    self.assertEqual(names(path), exact if sharing else generic)
        with patch.object(server, "_peer_share_session_names", return_value=True):
            titles[0]["title"] = "  /opt/acme/internal/roadmap.md  "
            companion.write_text(json.dumps(dict(stateSHA256=hashlib.sha256(state_path.read_bytes()).hexdigest(), titles=titles)))
            for path in ("/api/dashboard-state", "/state"):
                self.assertEqual(names(path), ["Ordinary label", *exact[1:]])
            self.write_state(dict(local, generatedAt="2026-01-01T00:00:01Z"))
            self.assertEqual(names("/api/dashboard-state"), ["Ordinary label"] * 3, "reject a stale companion")
        status, _, _ = self.request("GET", "/dashboard-titles/state-t3-titles.json")
        self.assertEqual(status, 404)

    def test_large_companion_restores_root_and_child_labels_and_hermes_grouping(self):
        import hashlib

        profile = "hermes-profile-" + "a" * 64
        label, title = "Profile fixture", "Conversation fixture"
        ids = [f"ses_fixtureRoot{i}" for i in range(4)]
        roots, entries = [], []
        for sid in ids:
            children = [dict(id=f"{sid}Child{i}", provider="opencode", role="agent", displayName="OpenCode session")
                        for i in range(61)]
            roots.append(dict(id=sid, provider="opencode", role="session", displayName="OpenCode session", children=children))
            entries.append(dict(id=sid, provider="opencode", ordinary="Root fixture name",
                                children={r["id"]: "Sample " + "x" * 237 for r in children}))
        for i in (23, 312):
            sid = f"hermes-conversation-{i:064x}"
            scope = dict(profileID=profile, kind="conversation", ordinal=i, profileLabel="Hermes profile #aaaaaaaa")
            roots.append(dict(id=sid, provider="hermes", role="session", hermesConversation=scope,
                              displayName=f"Hermes profile #aaaaaaaa {i}"))
            entries.append(dict(id=sid, provider="hermes", scope=dict(scope, profileLabel=label, title=title)))
        self.write_state(dict(schemaVersion=1, generatedAt="2026-01-01T00:00:00Z", sessions=roots))
        state_path = Path(server.STATE_PATH)
        companion = state_path.with_name("dashboard-titles") / "state-t3-titles.json"
        companion.parent.mkdir(mode=0o700)
        payload = json.dumps(dict(stateSHA256=hashlib.sha256(state_path.read_bytes()).hexdigest(),
                                  titles=entries), separators=(",", ":")).encode()
        self.assertLessEqual(len(payload), 71821)
        prefs = state_path.with_name("prefs.plist")
        with patch.object(server, "PREFERENCES_PATH", prefs):
            for sharing, size in ((False, 71821), (True, 71821), (True, 512 * 1024), (True, 512 * 1024 + 1), (False, 71821)):
                companion.write_bytes(payload.ljust(size, b" "))
                prefs.write_bytes(plistlib.dumps({"peerShareSessionNames": sharing}))
                names_visible = sharing and size <= 512 * 1024
                status, headers, body = self.request("GET", "/api/state")
                self.assertEqual(status, 200)
                rows = json.loads(body)["sessions"]
                for row, entry in zip(rows[:4], entries):
                    self.assertEqual(row["displayName"], entry["ordinary"] if names_visible else "OpenCode session")
                    self.assertNotIn("displayNameSource", row)
                    for child in row["children"]:
                        want = entry["children"][child["id"]] if names_visible else "OpenCode session"
                        self.assertEqual(child["displayName"], want)
                for row, ordinal in zip(rows[4:], (23, 312)):
                    scope = row["hermesConversation"]
                    self.assertEqual((scope["profileID"], scope["kind"], scope["ordinal"]), (profile, "conversation", ordinal))
                    self.assertEqual(scope.get("title"), title if names_visible else None)
                    want = label if names_visible else "Hermes profile #aaaaaaaa"
                    self.assertEqual(scope["profileLabel"], want)
                    self.assertEqual(row["displayName"], f"{want} {ordinal}")
                head_status, head_headers, head_body = self.request("HEAD", "/api/state")
                self.assertEqual((head_status, head_headers["content-length"], head_body), (200, headers["content-length"], b""))

    def test_busy_export_restores_names_for_every_retained_child(self):
        import hashlib

        # 69 is the original incident; 100 is the native live-work budget.
        state_path = Path(server.STATE_PATH)
        companion = state_path.with_name("dashboard-titles") / "state-t3-titles.json"
        companion.parent.mkdir(mode=0o700)
        prefs = state_path.with_name("prefs.plist")
        with patch.object(server, "PREFERENCES_PATH", prefs):
            for count in (69, 100):
                children = [dict(id=f"child-{i}", provider="claude", role="agent", displayName="Claude session")
                            for i in range(count)]
                root = dict(id="fixture-root", provider="claude", role="session", children=children)
                self.write_state(dict(schemaVersion=1, sessions=[root]))
                names = {child["id"]: f"Delegated work {i}" for i, child in enumerate(children)}
                # A map entry not in the published roster cannot create a row.
                entry = dict(id=root["id"], provider="claude", children={**names, "unknown": "Not a row"})
                companion.write_text(json.dumps(dict(stateSHA256=hashlib.sha256(state_path.read_bytes()).hexdigest(),
                                                     titles=[entry])))
                for sharing in (False, True):
                    with self.subTest(count=count, sharing=sharing):
                        prefs.write_bytes(plistlib.dumps({"peerShareSessionNames": sharing}))
                        status, _, raw = self.request("GET", "/api/state")
                        self.assertEqual(status, 200)
                        actual = json.loads(raw)["sessions"][0]["children"]
                        retained = children[:server.MAX_PEER_CHILDREN_PER_SESSION]
                        self.assertEqual([row["id"] for row in actual], [row["id"] for row in retained])
                        self.assertEqual([row["displayName"] for row in actual],
                                         [names[r["id"]] if sharing else "Claude session" for r in retained])

    def test_state_feed_has_no_peer_splice_over_http(self):
        self.write_state({"schemaVersion": 1, "machineName": "Office Mac",
                          "generatedAt": "2026-09-20T09:00:00Z", "sessions": []})
        status, _headers, body = self.get("/state")
        self.assertEqual(status, 200)
        parsed = json.loads(body)
        self.assertIn("stale", parsed)
        self.assertIn("schemaTooNew", parsed)
        self.assertNotIn("machines", parsed)
        self.assertNotIn("peer", parsed)
        # The peer-allowlisted /api/state does not splice in dashboard state.
        status, _headers, raw = self.get("/api/state")
        self.assertEqual(status, 200)
        self.assertNotIn(b"stale", raw)
        self.assertNotIn(b"schemaTooNew", raw)
        self.assertNotIn(b"machines", raw)

    def test_state_feed_reports_stale_and_schema_too_new_over_http(self):
        old = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 120))
        self.write_state({"schemaVersion": 2, "machineName": "Office Mac",
                          "generatedAt": old, "sessions": []})
        parsed = json.loads(self.get("/state")[2])
        self.assertTrue(parsed["stale"])
        self.assertTrue(parsed["schemaTooNew"])

    def test_state_feed_is_404_when_the_local_export_is_absent(self):
        self.state_path.unlink()
        self.assertEqual(self.get("/state")[0], 404)


class ServedTaskTelemetryTests(_LoopbackHandlerTestCase):
    """No state route serves raw task ids, task labels or process PIDs.

    The export keeps them for the app's own loopback Blob World. This server
    can answer allowed remote clients, so every route projects them the way
    NetworkStateProjection does: salted ids, fixed labels, no PID, no start
    time, at most 64 tasks per row, regardless of the session-name opt-in.
    """

    RAW_TASK_IDS = ("synthetic-child-job-42", "synthetic-root-job-7")

    def fixture_state(self):
        child_id, root_id = self.RAW_TASK_IDS
        child_task = dict(id=child_id, kind="shell", label="npm run build --prefix /opt/acme",
                          startedAt="2026-12-11T10:00:00Z", process="running", pid=4242,
                          cpuPercent=37.5, memoryBytes=1_048_576)
        root_task = dict(id=root_id, kind="monitor", label="tail -f /opt/acme/log",
                         startedAt="2026-12-11T10:00:01Z", process="unobserved", pid=4243)
        junk = [dict(id="odd-kind", kind="daemon", process="running", pid=1),
                dict(id="odd-process", kind="shell", process="zombie", pid=2),
                dict(kind="shell", process="running", pid=3),
                dict(id="bad-meter", kind="shell", process="exited", cpuPercent=True, memoryBytes=-1)]
        child = dict(id="child-1", provider="claude", role="agent", status="available", pid=6161,
                     displayName="Claude session")
        root = dict(id="12345678-abcd-4234-8234-123456789001", provider="claude", role="session",
                    status="available", operationalState="agentsWorking", pid=5151, shellCount=1, monitorCount=1,
                    displayName="Claude session", children=[child], backgroundTasks=[child_task, root_task, *junk])
        return {"schemaVersion": 1, "machineName": "Office Mac", "generatedAt": "2999-01-01T00:00:00Z",
                "sessions": [root]}

    def served_roots(self, path):
        status, headers, body = self.get(path)
        self.assertEqual(status, 200, path)
        self.assertEqual(int(headers["content-length"]), len(body))
        decoded = json.loads(body)
        if path == "/api/dashboard-state":
            decoded = next(machine["state"] for machine in decoded["machines"] if machine["origin"] == "local")
        return body, decoded["sessions"]

    def assert_projected(self, body, roots):
        for raw in (*self.RAW_TASK_IDS, "npm run build", "tail -f", "/opt/acme", "startedAt", '"pid"'):
            self.assertNotIn(raw.encode(), body)
        root = roots[0]
        self.assertNotIn("pid", root)
        self.assertNotIn("pid", root["children"][0])
        tasks = root["backgroundTasks"]
        self.assertEqual([(t["kind"], t["label"], t["process"]) for t in tasks],
                         [("shell", "Background shell", "running"), ("monitor", "Monitor", "unobserved"),
                          ("shell", "Background shell", "exited")])
        for task in tasks:
            self.assertRegex(task["id"], r"^work-[0-9a-f]{32}$")
            self.assertLessEqual(set(task), {"id", "kind", "label", "process", "cpuPercent", "memoryBytes"})
        self.assertEqual((tasks[0]["cpuPercent"], tasks[0]["memoryBytes"]), (37.5, 1_048_576))
        self.assertNotIn("cpuPercent", tasks[2])
        self.assertNotIn("memoryBytes", tasks[2])
        # The badge inputs the dashboard and Blob World read stay as exported.
        self.assertEqual((root["operationalState"], root["shellCount"], root["monitorCount"]), ("agentsWorking", 1, 1))
        return [task["id"] for task in tasks]

    def test_every_state_route_projects_task_ids_and_pids(self):
        self.write_state(self.fixture_state())
        ids = None
        for sharing in (False, True):
            with patch.object(server, "_peer_share_session_names", return_value=sharing):
                for path in ("/api/state", "/api/dashboard-state", "/state"):
                    with self.subTest(path=path, sharing=sharing):
                        served = self.assert_projected(*self.served_roots(path))
                        # Stable across routes and polls, so a robot keeps its body.
                        ids = ids or served
                        self.assertEqual(served, ids)
                for path in ("/api/state", "/state"):
                    status, headers, body = self.head(path)
                    self.assertEqual((status, body), (200, b""))
                    self.assertEqual(headers["content-length"], str(len(self.get(path)[2])))

    def test_served_tasks_are_capped_at_the_peer_bound(self):
        state = self.fixture_state()
        prefix = "synthetic-job-"
        state["sessions"][0]["backgroundTasks"] = [
            dict(id=f"{prefix}{i}", kind="shell", process="running", pid=7000 + i) for i in range(100)]
        self.write_state(state)
        for path in ("/api/state", "/api/dashboard-state", "/state"):
            with self.subTest(path=path):
                body, roots = self.served_roots(path)
                # NetworkStateProjection's prefix(64).
                self.assertEqual(len(roots[0]["backgroundTasks"]), 64)
                self.assertNotIn(prefix.encode(), body)
                self.assertNotIn(b'"pid"', body)

    def test_peer_document_is_projected_before_it_is_served(self):
        # An older peer's Python service still forwards its raw export.
        remote = self.fixture_state()
        remote["machineName"] = "Parent"
        local = {"schemaVersion": 1, "generatedAt": "2999-01-01T00:00:00Z", "sessions": []}
        combined = server.build_dashboard_payload(
            local,
            {"enabled": True, "address": "100.64.0.42"},
            fetcher=lambda _url: remote,
            freshness_tracker=server.SnapshotFreshness(),
            local_freshness_tracker=server.SnapshotFreshness(),
            fetch_memo=server.PeerFetchMemo(),
        )
        peer = next(machine["state"] for machine in combined["machines"] if machine["origin"] == "peer")
        self.assert_projected(json.dumps(peer).encode(), peer["sessions"])

    def test_reader_status_is_never_passed_on(self):
        # #65: only the native app reads a peer's reader status, after
        # validating it. Neither a valid nor a forged value leaves here.
        forged = ["codex", "read denied", "/fixture/private", {"provider": "hermes"}]
        for value in (forged, ["codex"], "read denied"):
            with self.subTest(value=value):
                remote = self.fixture_state()
                remote.update(platform="linux", unreadProviders=value)
                local = {"schemaVersion": 1, "generatedAt": "2999-01-01T00:00:00Z", "sessions": []}
                combined = server.build_dashboard_payload(
                    local,
                    {"enabled": True, "address": "100.64.0.42"},
                    fetcher=lambda _url: remote,
                    freshness_tracker=server.SnapshotFreshness(),
                    local_freshness_tracker=server.SnapshotFreshness(),
                    fetch_memo=server.PeerFetchMemo(),
                )
                peer = next(machine["state"] for machine in combined["machines"] if machine["origin"] == "peer")
                self.assertNotIn("unreadProviders", peer)
                self.assertEqual(len(peer["sessions"]), 1, "the machine itself is still shown")
                body = json.dumps(combined)
                self.assertNotIn("read denied", body)
                self.assertNotIn("/fixture/private", body)
                local_state = self.fixture_state()
                local_state["unreadProviders"] = value
                self.write_state(local_state)
                for path in ("/api/state", "/api/dashboard-state", "/state"):
                    status, _headers, served = self.get(path)
                    self.assertEqual(status, 200, path)
                    self.assertNotIn(b"unreadProviders", served, path)
                    self.assertNotIn(b"read denied", served, path)


class PwaInstallFileTests(_LoopbackHandlerTestCase):
    """Home-screen install files: only the fixed manifest and icons."""

    def test_manifest_and_icons_are_served_with_types(self):
        for route, (_, content_type) in server.PWA_FILES.items():
            status, headers, body = self.get(route)
            self.assertEqual(status, 200, route)
            self.assertEqual(headers["content-type"], content_type, route)
            self.assertTrue(body, route)
            self.assertEqual(self.head(route)[0], 200, route)
        manifest = json.loads(self.get("/pwa/manifest.webmanifest")[2])
        self.assertEqual(manifest["display"], "standalone")
        self.assertEqual(manifest["start_url"], "/")
        for icon in manifest["icons"]:
            self.assertIn(icon["src"], server.PWA_FILES)

    def test_nothing_else_under_pwa_is_served(self):
        for route in ("/pwa/", "/pwa", "/pwa/server.py", "/pwa/../server.py",
                      "/pwa/icon-999.png", "/pwa/manifest.webmanifest?x=1"):
            self.assertEqual(self.get(route)[0], 404, route)

    def test_page_links_every_install_file_it_names(self):
        html = (Path(server.__file__).resolve().parent / "index.html").read_text(encoding="utf-8")
        for href in ("/pwa/manifest.webmanifest", "/pwa/icon-180.png", "/pwa/icon-192.png"):
            self.assertIn('href="%s"' % href, html)
            self.assertIn(href, server.PWA_FILES)


class AccessLogSuppressionTests(unittest.TestCase):
    """The noisy routes are muted in the service log; nothing else is."""

    def test_spammy_routes_are_suppressed_in_the_access_log(self):
        # The scene polls /state every 1.5s and the page polls /api/* on a
        # timer; unsuppressed these lines flood the service log. The handler
        # needs no socket for log_message, only address_string().
        probe = object.__new__(server.DashboardHandler)
        probe.client_address = ("127.0.0.1", 0)
        suppressed = ["GET /api/usage HTTP/1.1", "GET /api/state HTTP/1.1",
                      "GET /state HTTP/1.1",
                      "GET /blobworld/main.js HTTP/1.1"]
        for line in suppressed:
            with self.subTest(line=line):
                output = io.StringIO()
                with contextlib.redirect_stderr(output):
                    probe.log_message('"%s" %s %s', line, "200", "-")
                self.assertEqual(output.getvalue(), "")
        output = io.StringIO()
        with contextlib.redirect_stderr(output):
            probe.log_message('"%s" %s %s', "GET /index.html HTTP/1.1", "200", "-")
        self.assertIn("/index.html", output.getvalue())


class UsageStateRouteTests(_LoopbackHandlerTestCase):
    """Plan 8 pass 2: `/api/usage` is a NEW, non-peer route.

    The payload is the app-written usage summary (completed accounting periods,
    aggregates only). It is served to the same peer-IP allowlist as everything
    else because it is already privacy-reduced, but it has its OWN file and its
    OWN byte bound, and it is never spliced into `/api/state`.
    """

    def setUp(self):
        super().setUp()
        self.usage_path = self._tmp / "usage-summary.json"

    def payload(self):
        return {
            "schemaVersion": 1,
            "generator": "visualizer.usage-report.summary",
            "generatedAt": "2026-09-19T10:00:00+02:00",
            "accountingZone": "America/New_York",
            "periods": [{
                "grain": "week",
                "period": "2026-W37",
                "status": "completed",
                "quality": "Exact",
                "totals": {"tokens": 123456, "costUSD": 12.34},
            }],
            "digest": "a" * 64,
        }

    def write_usage(self, raw):
        self.usage_path.write_bytes(raw)
        return raw

    def write_payload(self):
        return self.write_usage(json.dumps(self.payload(), indent=2).encode("utf-8"))

    def assert_no_path_or_archive_string_leaks(self, body):
        text = body.decode("utf-8", "replace")
        self.assertNotIn(str(self.usage_path), text)
        self.assertNotIn(str(self._tmp), text)
        self.assertNotIn("usage-summary.json", text)
        self.assertNotIn("/Users/", text)
        self.assertNotIn(".claude", text)
        self.assertNotIn("usage-reports", text)
        self.assertNotIn("usage-ledger", text)

    def test_usage_summary_is_served_byte_for_byte_with_no_cache(self):
        encoded = self.write_payload()
        status, headers, body = self.get("/api/usage")
        self.assertEqual(status, 200)
        self.assertEqual(headers["content-type"], "application/json")
        self.assertEqual(headers["cache-control"], "no-cache")
        self.assertEqual(int(headers["content-length"]), len(encoded))
        self.assertEqual(body, encoded)
        self.assert_no_path_or_archive_string_leaks(body)
        # Exact-match route: nothing is routed as a subtree of it.
        self.assertEqual(self.get("/api/usage/extra")[0], 404)

    def test_head_usage_is_headers_only_and_matches_content_length(self):
        encoded = self.write_payload()
        status, headers, body = self.head("/api/usage")
        self.assertEqual(status, 200)
        self.assertEqual(body, b"")
        self.assertEqual(int(headers["content-length"]), len(encoded))
        self.assertEqual(headers["content-type"], "application/json")

    def test_missing_usage_summary_is_404(self):
        self.assertFalse(self.usage_path.exists())
        status, _headers, body = self.get("/api/usage")
        self.assertEqual(status, 404)
        self.assert_no_path_or_archive_string_leaks(body)
        self.assertEqual(self.head("/api/usage")[0], 404)

    def test_malformed_usage_summary_is_503(self):
        self.write_usage(b"{not json at all")
        status, _headers, body = self.get("/api/usage")
        self.assertEqual(status, 503)
        self.assert_no_path_or_archive_string_leaks(body)
        self.assertEqual(self.head("/api/usage")[0], 503)

    def test_usage_summary_must_be_a_json_object(self):
        self.write_usage(b"[1, 2, 3]")
        self.assertEqual(self.get("/api/usage")[0], 503)

    def test_usage_summary_over_its_own_bound_is_503_and_never_read(self):
        oversize = server.MAX_USAGE_STATE_BYTES + 1
        # Deliberately far below MAX_PEER_STATE_BYTES: this proves the route is
        # refused by its OWN bound, not by the peer payload's.
        self.assertLess(oversize, server.MAX_PEER_STATE_BYTES)
        self.write_usage(b"x" * oversize)
        self.assertEqual(self.usage_path.stat().st_size, oversize)

        opened = []
        original_open = Path.open

        def recording_open(self, *args, **kwargs):
            if Path(self) == self.usage_path:
                opened.append(str(self))
                raise OSError("body must not be read")
            return original_open(self, *args, **kwargs)

        Path.open = recording_open
        self.addCleanup(setattr, Path, "open", original_open)
        status, _headers, body = self.get("/api/usage")
        self.assertEqual(status, 503)
        self.assertEqual(opened, [], "stat() must refuse the file before any read")
        self.assert_no_path_or_archive_string_leaks(body)

    def test_read_usage_state_enforces_its_own_bound_before_reading(self):
        self.write_usage(b"x" * (server.MAX_USAGE_STATE_BYTES + 1))
        with self.assertRaises(ValueError):
            server._read_usage_state()
        encoded = self.write_payload()
        raw, decoded = server._read_usage_state()
        self.assertEqual(decoded["accountingZone"], "America/New_York")
        self.assertEqual(raw, encoded)
        self.usage_path.unlink()
        with self.assertRaises(FileNotFoundError):
            server._read_usage_state()

    def test_usage_bound_is_separate_from_the_peer_state_bound(self):
        self.assertEqual(server.MAX_USAGE_STATE_BYTES, 2 * 1024 * 1024)
        self.assertNotEqual(server.MAX_USAGE_STATE_BYTES, server.MAX_PEER_STATE_BYTES)
        self.assertLess(server.MAX_USAGE_STATE_BYTES, server.MAX_PEER_STATE_BYTES)
        # The module constant is repointed by this harness, so assert the
        # documented default location from source instead of the patched value.
        source = (Path(__file__).parent / "server.py").read_text(encoding="utf-8")
        self.assertIn(
            'USAGE_STATE_PATH = Path.home() / "Library" / "Application Support" / "visualizer" / "usage-summary.json"',
            source,
        )
        self.assertIn("MAX_USAGE_STATE_BYTES = 2 * 1024 * 1024", source)
        default = Path.home() / "Library" / "Application Support" / "visualizer" / "usage-summary.json"
        self.assertEqual(default.name, "usage-summary.json")
        self.assertEqual(server.USAGE_STATE_PATH, self.usage_path)

    def test_api_state_bytes_are_unchanged_by_the_usage_route(self):
        encoded = self.write_payload()
        raw_before = self.state_path.read_bytes()
        self.assertEqual(self.get("/api/usage")[0], 200)
        status, _headers, body = self.get("/api/state")
        self.assertEqual(status, 200)
        # /api/state is byte-for-byte the export: the new route widened nothing.
        self.assertEqual(body, raw_before)
        self.assertNotIn(b"usage", body.lower())
        self.assertNotIn(b"periods", body)
        self.assertNotIn(b"accountingZone", body)
        self.assertNotIn(json.loads(encoded)["digest"].encode("ascii"), body)
        combined = self.get("/api/dashboard-state")[2]
        self.assertNotIn(b"usage", combined.lower())
        self.assertEqual(json.loads(combined)["machines"][0]["state"], json.loads(raw_before))

    def test_usage_route_is_absent_from_the_peer_fetch_contract(self):
        # The usage payload is served to the same allowlist but is NOT a peer
        # route: it never appears in the peer fetch URL candidates, and the
        # local export the peers exchange carries no usage fields.
        self.assertEqual(server._peer_state_url_candidates("100.64.0.42"),
                         ["http://100.64.0.42:8078/api/state",
                          "http://100.64.0.42:8077/api/state"])
        self.write_payload()
        _raw, decoded = server._read_local_state()
        self.assertNotIn("usage", json.dumps(decoded).lower())
        self.write_state({"schemaVersion": 1, "machineName": "Office Mac",
                          "generatedAt": "2099-01-01T00:00:00Z", "sessions": []})
        self.assertNotIn(b"usage", server._read_local_state()[0].lower())


class UsageHistoryRouteTests(_LoopbackHandlerTestCase):
    """s127: `/api/usage-history` serves the app's day-by-day usage history.

    Same contract as `/api/usage`: its OWN file and byte bound, the same
    peer-IP allowlist, GET and HEAD, and never spliced into `/api/state`,
    `/api/dashboard-state` or the peer fetch.
    """

    def setUp(self):
        super().setUp()
        self.history_path = self._tmp / "usage-history.json"

    def payload(self):
        return {
            "schemaVersion": 1,
            "generator": "visualizer.usage-history",
            "generatedAt": "2026-09-24T10:00:00Z",
            "accountingZone": "America/New_York",
            "firstDay": "2026-09-19",
            "lastDay": "2026-09-24",
            "metrics": ["tokens", "input", "cacheRead", "cacheWrite", "output", "calls",
                        "estimatedAPIMicros", "subscriptionEquivalentMicros", "actualAPIMicros",
                        "reportedUnknownMicros", "facts"],
            "dimensions": {"tool": {"label": "Tool", "series": [{"key": "hermes", "label": "Hermes", "slot": 5}]}},
            "days": [{"day": "2026-09-24", "total": [10, 1, 8, 0, 1, 2, 0, 0, 0, 0, 1],
                      "tool": [[0, 10, 1, 8, 0, 1, 2, 0, 0, 0, 0, 1]]}],
            "weeks": [],
            "coverage": {"state": "complete", "reasons": []},
        }

    def write_history(self, raw):
        self.history_path.write_bytes(raw)
        return raw

    def write_payload(self, payload=None):
        return self.write_history(json.dumps(payload or self.payload()).encode("utf-8"))

    def assert_no_path_leaks(self, body):
        text = body.decode("utf-8", "replace")
        for fragment in (str(self.history_path), str(self._tmp), "usage-history.json", "/Users/", ".claude"):
            self.assertNotIn(fragment, text)

    def test_live_ledger_marks_legacy_and_changed_history_stale(self):
        ledger = self._tmp / "usage-ledger.db"
        ledger.write_bytes(b"fixture ledger revision one")
        self.write_payload()
        status, _, body = self.get("/api/usage-history")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["freshness"], "stale")
        document = self.payload()
        st = ledger.stat()
        document["ledgerStamp"] = f"{st.st_ino}:{st.st_size}:{st.st_mtime_ns}|none"
        self.write_payload(document)
        self.assertNotIn("freshness", json.loads(self.get("/api/usage-history")[2]))
        ledger.write_bytes(b"fixture ledger revision two with new facts")
        self.assertEqual(json.loads(self.get("/api/usage-history")[2])["freshness"], "stale")
        self.assertEqual(json.loads(self.get("/api/usage-history")[2])["days"], document["days"])

    def test_cadence_grace_and_publisher_failure_are_truthful(self):
        from unittest.mock import patch
        ledger = self._tmp / "usage-ledger.db"
        ledger.write_bytes(b"revision one")
        document = self.payload()
        stamp = ledger.stat()
        document["ledgerStamp"] = f"{stamp.st_ino}:{stamp.st_size}:{stamp.st_mtime_ns}|none"
        self.write_payload(document)
        ledger.write_bytes(b"revision two with a changed size")
        generated = server.datetime.fromisoformat(document["generatedAt"].replace("Z", "+00:00")).timestamp()
        for age in (0, 60, 90):
            with patch.object(server.time, "time", return_value=generated + age):
                self.assertNotIn("freshness", server._read_usage_history(self.history_path)[1])
        with patch.object(server.time, "time", return_value=generated + 91):
            self.assertEqual(server._read_usage_history(self.history_path)[1]["freshness"], "stale")
        self.history_path.with_suffix(".json.status").write_text(json.dumps({"failing": True}))
        with patch.object(server.time, "time", return_value=generated + 1):
            self.assertEqual(server._read_usage_history(self.history_path)[1]["freshness"], "stale")

    def test_explicit_publisher_failure_is_stale_even_without_a_ledger(self):
        status = self.history_path.with_suffix(".json.status")
        self.assertFalse((self._tmp / "usage-ledger.db").exists())
        # Standalone document with no status: legacy compatibility, no marker.
        self.write_payload()
        self.assertNotIn("freshness", server._read_usage_history(self.history_path)[1])
        # An explicit failure marks the retained history stale, ledger or not.
        status.write_text(json.dumps({"failing": True}))
        data, decoded = server._read_usage_history(self.history_path)
        self.assertEqual(decoded["freshness"], "stale")
        self.assertEqual(json.loads(data)["freshness"], "stale")
        self.assertEqual(decoded["days"], self.payload()["days"])
        # A later successful publish clears it.
        status.write_text(json.dumps({"failing": False}))
        self.assertNotIn("freshness", server._read_usage_history(self.history_path)[1])
        # An unreadable or oversized status is no evidence of failure.
        status.write_text("not json")
        self.assertNotIn("freshness", server._read_usage_history(self.history_path)[1])

    # Fractional mtimes whose seconds-as-Double text differs between Swift and
    # Python (e.g. ...0.0001001 vs ...0.0001). Mirrors the list in
    # Tests/CollectorLinuxTests/UsageHistory161Tests.swift.
    FRACTIONAL_MTIME_NS = (1794683000000100001, 1794683000123456789, 1794683000999999999, 1794683001000000001)

    @staticmethod
    def swift_ledger_stamp(path):
        """The stamp `UsageHistoryPublication.ledgerStamp` emits for one file:
        `inode:size:mtimeNanoseconds`, integers from stat."""
        st = path.stat()
        return f"{st.st_ino}:{st.st_size}:{st.st_mtime_ns}"

    def swift_stamp_pair(self, ledger):
        wal = ledger.with_name(ledger.name + "-wal")
        return self.swift_ledger_stamp(ledger) + "|" + (self.swift_ledger_stamp(wal) if wal.exists() else "none")

    def history_freshness(self, ledger):
        document = self.payload()
        document["ledgerStamp"] = self.swift_stamp_pair(ledger)
        self.write_payload(document)
        status, _, body = self.get("/api/usage-history")
        self.assertEqual(status, 200)
        return json.loads(body).get("freshness")

    def test_swift_ledger_stamp_with_fractional_mtimes_is_current_when_unchanged(self):
        ledger = self._tmp / "usage-ledger.db"
        wal = self._tmp / "usage-ledger.db-wal"
        for mtime_ns in self.FRACTIONAL_MTIME_NS:
            with self.subTest(mtime_ns=mtime_ns):
                ledger.write_bytes(b"fixture ledger revision one")
                os.utime(ledger, ns=(mtime_ns, mtime_ns))
                if wal.exists():
                    wal.unlink()
                self.assertEqual(self.history_freshness(ledger), None)
                # Same bytes, same size, only the mtime moves by one nanosecond.
                os.utime(ledger, ns=(mtime_ns + 1, mtime_ns + 1))
                self.write_payload(dict(self.payload(), ledgerStamp=self.swift_ledger_stamp(ledger) + "|none"))
                os.utime(ledger, ns=(mtime_ns, mtime_ns))
                self.assertEqual(json.loads(self.get("/api/usage-history")[2]).get("freshness"), "stale")
                # A WAL beside the ledger is part of the stamp, unchanged and changed.
                os.utime(ledger, ns=(mtime_ns, mtime_ns))
                wal.write_bytes(b"wal frames")
                os.utime(wal, ns=(mtime_ns + 7, mtime_ns + 7))
                self.assertEqual(self.history_freshness(ledger), None)
                os.utime(wal, ns=(mtime_ns + 8, mtime_ns + 8))
                self.assertEqual(json.loads(self.get("/api/usage-history")[2]).get("freshness"), "stale")
                wal.write_bytes(b"wal frames plus more")
                self.assertEqual(json.loads(self.get("/api/usage-history")[2]).get("freshness"), "stale")
                wal.unlink()
                self.assertEqual(json.loads(self.get("/api/usage-history")[2]).get("freshness"), "stale")

    def test_legacy_float_second_stamp_is_stale_not_current(self):
        ledger = self._tmp / "usage-ledger.db"
        ledger.write_bytes(b"fixture ledger revision one")
        os.utime(ledger, ns=(self.FRACTIONAL_MTIME_NS[0],) * 2)
        st = ledger.stat()
        document = self.payload()
        document["ledgerStamp"] = f"{st.st_ino}:{st.st_size}:{st.st_mtime}|none"
        self.write_payload(document)
        self.assertEqual(json.loads(self.get("/api/usage-history")[2])["freshness"], "stale")

    def test_history_is_served_byte_for_byte_with_no_cache(self):
        encoded = self.write_payload()
        status, headers, body = self.get("/api/usage-history")
        self.assertEqual(status, 200)
        self.assertEqual(headers["content-type"], "application/json")
        self.assertEqual(headers["cache-control"], "no-cache")
        self.assertEqual(int(headers["content-length"]), len(encoded))
        self.assertEqual(body, encoded)
        # Exact-match route: nothing is routed as a subtree or a sibling of it.
        for route in ("/api/usage-history/extra", "/api/usage-history.json", "/api/usage-historyx"):
            with self.subTest(route=route):
                self.assertEqual(self.get(route)[0], 404)

    @staticmethod
    def full_size_history(day_count, machine_count=2):
        """SYNTHETIC history in the producer's real shape and roughly the owner's
        density (~250 values a day). Mirrors `syntheticFullSizeUsageHistory` in
        Tests/RegressionTests/DashboardPrivacyTests.swift; no real data."""
        widths = [("billing", 4), ("machine", machine_count), ("model", 22), ("provider", 8), ("tool", 4)]

        def vector(seed):
            return [0 if (index + seed) % 3 == 0 else (seed * 7919 + index * 104729) % 1000 for index in range(21)]

        def breakdown(seed):
            row = {"total": vector(seed)}
            for offset, (dimension, width) in enumerate(widths):
                active = min(width, 1 + (seed + offset) % 3)
                row[dimension] = [[(seed + slot) % width] + vector(seed + slot) for slot in range(active)]
            return row

        start = time.mktime((2025, 1, 1, 12, 0, 0, 0, 0, -1))
        keys = [time.strftime("%Y-%m-%d", time.localtime(start + 86400 * index)) for index in range(day_count)]
        days = [dict(breakdown(index), day=key) for index, key in enumerate(keys)]
        hours = [dict(breakdown(hour), hour=f"{keys[-1]}T{hour:02d}") for hour in range(18)]
        return {
            "schemaVersion": 1, "generator": "visualizer.usage-history", "accountingZone": "America/New_York",
            "generatedAt": "2026-10-04T00:00:00Z", "firstDay": keys[0], "lastDay": keys[-1],
            "metrics": [f"metric{index}" for index in range(21)], "days": days,
            "dimensions": {dimension: {"label": dimension.title(), "series": [
                {"key": f"{dimension}-series-{slot}", "label": f"Series {slot}", "slot": slot} for slot in range(width)]}
                for dimension, width in widths},
            "machines": {f"machine-synthetic{machine}": {
                "days": [day for index, day in enumerate(days) if index % machine_count == machine],
                "weeks": [dict(breakdown(index), week=f"W{index // 7 + 1}", start=keys[index], approximate=False, weekOnly=False)
                          for index in range(0, day_count, 7)],
                "hours": hours if machine == 0 else []} for machine in range(machine_count)},
            "hours": {"days": [keys[-1]], "entries": hours, "recordedSince": f"{keys[-1]}T00", "tools": []},
            "coverage": {"state": "partial", "reasons": ["calls_not_recorded_by_every_source"]},
        }

    def test_full_size_history_is_served_whole_like_the_app_route(self):
        # Parity with the Swift route: the app's projection refused a history of
        # more than 65,536 JSON values with 503. This route has no value budget
        # at all — only the 4 MiB byte bound — and forwards the app's bytes.
        def count(value):
            if isinstance(value, list):
                return 1 + sum(count(item) for item in value)
            if isinstance(value, dict):
                return 1 + sum(count(item) for item in value.values())
            return 1
        for day_count in (200, 1100):
            with self.subTest(days=day_count):
                document = self.full_size_history(day_count)
                encoded = self.write_payload(document)
                self.assertGreater(count(document), 65_536)
                self.assertLessEqual(len(encoded), server.MAX_USAGE_HISTORY_BYTES)
                status, _headers, body = self.get("/api/usage-history")
                self.assertEqual(status, 200)
                self.assertEqual(body, encoded)
                self.assertEqual(len(json.loads(body)["days"]), day_count)

    def test_head_history_is_headers_only(self):
        encoded = self.write_payload()
        status, headers, body = self.head("/api/usage-history")
        self.assertEqual(status, 200)
        self.assertEqual(body, b"")
        self.assertEqual(int(headers["content-length"]), len(encoded))

    def test_missing_history_is_404_without_a_path(self):
        status, _headers, body = self.get("/api/usage-history")
        self.assertEqual(status, 404)
        self.assert_no_path_leaks(body)
        self.assertEqual(self.head("/api/usage-history")[0], 404)

    def test_malformed_wrong_or_non_object_history_is_503(self):
        wrong = self.payload()
        wrong["generator"] = "visualizer.usage-report.summary"
        newer = self.payload()
        newer["schemaVersion"] = 2
        no_days = self.payload()
        del no_days["days"]
        for raw in (b"{not json", b"[1, 2]", json.dumps(wrong).encode(), json.dumps(newer).encode(),
                    json.dumps(no_days).encode()):
            with self.subTest(raw=raw[:40]):
                self.write_history(raw)
                status, _headers, body = self.get("/api/usage-history")
                self.assertEqual(status, 503)
                self.assert_no_path_leaks(body)

    def test_history_over_its_own_bound_is_503_and_never_read(self):
        self.assertEqual(server.MAX_USAGE_HISTORY_BYTES, 4 * 1024 * 1024)
        self.assertLess(server.MAX_USAGE_HISTORY_BYTES, server.MAX_PEER_STATE_BYTES)
        self.write_history(b"x" * (server.MAX_USAGE_HISTORY_BYTES + 1))
        opened = []
        original_open = Path.open

        def recording_open(path_self, *args, **kwargs):
            if Path(path_self) == self.history_path:
                opened.append(str(path_self))
                raise OSError("body must not be read")
            return original_open(path_self, *args, **kwargs)

        Path.open = recording_open
        self.addCleanup(setattr, Path, "open", original_open)
        self.assertEqual(self.get("/api/usage-history")[0], 503)
        self.assertEqual(opened, [], "stat() must refuse the file before any read")

    def test_default_location_and_bound_are_stated_in_source(self):
        source = (Path(__file__).parent / "server.py").read_text(encoding="utf-8")
        self.assertIn(
            'USAGE_HISTORY_PATH = Path.home() / "Library" / "Application Support" / "visualizer" / "usage-history.json"', source)
        self.assertIn("MAX_USAGE_HISTORY_BYTES = 4 * 1024 * 1024", source)

    def test_get_and_head_share_the_route(self):
        get_source = inspect.getsource(server.DashboardHandler.do_GET)
        head_source = inspect.getsource(server.DashboardHandler.do_HEAD)
        self.assertIn('"/api/usage-history"', get_source)
        self.assertIn('"/api/usage-history"', head_source)

    def test_history_never_reaches_the_peer_shared_documents(self):
        encoded = self.write_payload()
        raw_before = self.state_path.read_bytes()
        self.assertEqual(self.get("/api/usage-history")[0], 200)
        status, _headers, body = self.get("/api/state")
        self.assertEqual(status, 200)
        self.assertEqual(body, raw_before)
        self.assertNotIn(b"usage-history", body)
        combined = self.get("/api/dashboard-state")[2]
        self.assertNotIn(b"visualizer.usage-history", combined)
        self.assertNotIn(json.loads(encoded)["firstDay"].encode(), combined)
        self.assertNotIn(b"usage-history", self.get("/state")[2])
        self.assertEqual(server._peer_state_url_candidates("100.64.0.42"),
                         ["http://100.64.0.42:8078/api/state",
                          "http://100.64.0.42:8077/api/state"])

    def test_history_route_is_refused_outside_the_allowlist(self):
        self.write_payload()
        # A DNS-rebinding Host is refused before the route is reached.
        status = self.raw_status(self.raw_request_line("/api/usage-history", "evil.example"))
        self.assertEqual(status, 403)


# Every rejection fixture and the ONE stable token the route must answer it with.







# Reviewed 1.4.7: only static dashboard/Blob World HTML bytes and lengths
# changed (summary wrapping + transient loading); route/privacy envelopes did not.
class FrozenWireContractTests(unittest.TestCase):
    def test_handler_matches_reviewed_wire_fixture_without_binding(self):
        from dashboard import contract_check
        actual = contract_check.snapshots()
        expected = json.loads(contract_check.FIXTURE.read_text())
        self.assertEqual(actual, expected)
        self.assertEqual(actual["stale"]["GET /api/dashboard-state"]["body"]["local"]["status"], "stale")
        self.assertEqual(actual["stale"]["GET /api/dashboard-state"]["body"]["machines"], [])
        self.assertEqual(actual["hostile"]["HEAD /api/dashboard-state"]["status"], 404)


# #164: the refusal page must not follow the host Python. 3.9/3.10 (macOS's
# python3) and 3.11+ ship other templates, status tables and HTTPStatus str().
class RefusalPagePortabilityTests(unittest.TestCase):
    HOST_TEMPLATE = "<p>host template %(code)d %(message)s %(explain)s</p>\n"

    @staticmethod
    def raw(request_line):
        from dashboard import contract_check
        from unittest.mock import patch
        sock = contract_check.MemorySocket(request_line + "Host: 127.0.0.1:8077\r\nConnection: close\r\n\r\n")
        with patch.object(server.DashboardHandler, "log_message", lambda *_: None):
            server.DashboardHandler(sock, ("127.0.0.1", 12345), contract_check.MemoryServer())
        header, _, body = bytes(sock.output).partition(b"\r\n\r\n")
        return header.decode("latin1"), body

    @contextlib.contextmanager
    def other_host_python(self):
        # Stand-in for any other http.server: its own template, content type
        # and phrase/explanation for every status.
        from http.server import BaseHTTPRequestHandler
        from unittest.mock import patch
        host_responses = {code: ("host phrase", "host explanation") for code in BaseHTTPRequestHandler.responses}
        with patch.object(BaseHTTPRequestHandler, "error_message_format", self.HOST_TEMPLATE), \
             patch.object(BaseHTTPRequestHandler, "error_content_type", "text/html"), \
             patch.object(BaseHTTPRequestHandler, "responses", host_responses):
            yield

    def test_frozen_wire_does_not_depend_on_the_host_error_page(self):
        from dashboard import contract_check
        expected = json.loads(contract_check.FIXTURE.read_text())
        with self.other_host_python():
            self.assertEqual(contract_check.snapshots(), expected)

    def test_refusal_bodies_are_the_pinned_page_byte_for_byte(self):
        cases = [
            ("GET /server.py HTTP/1.1\r\n", 404, "Not Found", "Not Found", "Nothing matches the given URI"),
            ("POST /api/state HTTP/1.1\r\n", 501, "Unsupported method ('POST')", "Unsupported method ('POST')",
             "Server does not support this operation"),
            # http.server's own parser refuses this one with message=None.
            ("GET /" + "a" * 70000 + " HTTP/1.1\r\n", 414, "Request-URI Too Long", "Request-URI Too Long",
             "URI is too long"),
        ]
        for line, code, reason, message, explain in cases:
            for host in (False, True):
                with self.subTest(code=code, other_host_python=host):
                    with self.other_host_python() if host else contextlib.nullcontext():
                        header, body = self.raw(line)
                    page = (server.DASHBOARD_ERROR_PAGE % {"code": code, "message": message,
                                                           "explain": explain}).encode()
                    self.assertTrue(header.startswith(f"HTTP/1.0 {code} {reason}\r\n"), header.splitlines()[0])
                    self.assertEqual(body, page)
                    self.assertIn(f"\r\nContent-Length: {len(page)}\r\n", header + "\r\n")
                    self.assertIn("\r\nContent-Type: text/html;charset=utf-8\r\n", header + "\r\n")
                    self.assertNotIn(b"host", body)

    def test_status_enum_renders_as_a_number(self):
        # Python 3.9/3.10 str(HTTPStatus.NOT_IMPLEMENTED) is the member name,
        # which the stock "%(code)s" put into the page.
        import enum

        class LegacyStatus(enum.IntEnum):
            NOT_IMPLEMENTED = 501
            __str__ = enum.Enum.__str__

        handler = server.DashboardHandler.__new__(server.DashboardHandler)
        handler.wfile, handler.request_version, handler.command = io.BytesIO(), "HTTP/1.1", "GET"
        handler.requestline, handler.client_address = "GET / HTTP/1.1", ("127.0.0.1", 12345)
        handler.log_message = lambda *_: None
        handler.send_error(LegacyStatus.NOT_IMPLEMENTED, "Unsupported method ('POST')")
        body = handler.wfile.getvalue().partition(b"\r\n\r\n")[2]
        self.assertIn(b"Error code explanation: 501 - Server does not support this operation.", body)
        self.assertNotIn(b"LegacyStatus", body)


if __name__ == "__main__":
    unittest.main()
