"""Execute the shipping embedded probe with fake Hermes objects only.

No real Hermes import, Portal request, credential read or sign-in directory.
"""
import contextlib
import io
import json
from pathlib import Path
import sys
import time
from types import ModuleType, SimpleNamespace as NS
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "Sources/ClaudeVisualizerCore/NousPortalAccount.swift"
SCRIPT = SOURCE.read_text().split('public static let script = #"""', 1)[1].split('"""#', 1)[0]


class NousUsageProbeTests(unittest.TestCase):
    def probe(self, **fields):
        info = NS(source="portal", logged_in=True, **fields)
        module = ModuleType("hermes_cli.nous_account")
        calls = []
        def read(**kwargs):
            calls.append(kwargs)
            return info
        setattr(module, "get_nous_portal_account_info", read)
        output = io.StringIO()
        # All path checks are fake, even the existence check; no credential file
        # is created, read or inspected by these tests.
        with patch.dict(sys.modules, {"hermes_cli": ModuleType("hermes_cli"), "hermes_cli.nous_account": module}), \
             patch.dict("os.environ", {"HERMES_HOME": "/fixture/home/Library/Application Support/visualizer/nous-login"}), \
             patch("os.path.expanduser", return_value="/fixture/home"), \
             patch("os.path.realpath", side_effect=lambda x: x), \
             patch("os.path.isfile", return_value=True), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
            exec(compile(SCRIPT, "embedded-nous-probe", "exec"), {})
        self.assertEqual(calls, [{"force_fresh": True}])
        return json.loads(output.getvalue())

    def gauge(self, **overrides):
        return dict(id="day", scope="all", label="Today", used_bp=7612,
                    resets_at_ms=int(time.time() * 1000) + 3600000) | overrides

    def test_stock_hermes_without_usage_window_keeps_credits(self):
        value = self.probe(paid_service_access_info=NS(total_usable_credits=18.4))
        self.assertEqual(value["totalUsable"], "18.4000")
        self.assertEqual(value["gauges"], [])
        self.assertIsNone(value["pausedReason"])

    def test_none_usage_window(self):
        self.assertEqual(self.probe(usage_window=None)["gauges"], [])

    def test_gauges_objects_and_top_tier_without_dollar_balance(self):
        value = self.probe(usage_window=NS(gauges=(NS(**self.gauge()), NS(**self.gauge(
            id="top_tier", scope="top_tier", used_bp=10000))), featured_model_ids=("never-export",),
            auto_top_up_enabled=True, keep_going_on_credits=True))
        self.assertEqual([g["used_bp"] for g in value["gauges"]], [7612, 10000])
        self.assertEqual(value["gauges"][1]["scope"], "top_tier")
        self.assertEqual(set(value["gauges"][0]), {"id", "scope", "label", "used_bp", "resets_at_ms"})
        self.assertNotIn("never-export", json.dumps(value))
        self.assertIsNone(value["totalUsable"])

    def test_malformed_entries_dropped_not_clamped_or_coerced(self):
        bad = [None, "bad", self.gauge(scope="future"), self.gauge(id=""), self.gauge(id="bad/id")]
        bad += [self.gauge(used_bp=n) for n in [True, False, -1, 10001, 1.5, "50", None]]
        value = self.probe(usage_window=NS(gauges=bad + [self.gauge(), self.gauge(used_bp=9999)]))
        self.assertEqual(len(value["gauges"]), 1)
        self.assertEqual(value["gauges"][0]["used_bp"], 7612)

    def test_reset_unknown_and_labels_bounded_sanitized(self):
        for reset in [True, "1", -1, 0, 10**19, 1.5, None]:
            with self.subTest(reset=reset):
                g = self.probe(usage_window=NS(gauges=[self.gauge(resets_at_ms=reset, label="<private/path>")]))["gauges"][0]
                self.assertIsNone(g["resets_at_ms"])
                self.assertEqual(g["label"], "day")
        g = self.probe(usage_window=NS(gauges=[self.gauge(label=" A\u202eB\n C " + "z" * 100)]))["gauges"][0]
        self.assertEqual(len(g["label"]), 80)
        self.assertNotIn("\u202e", g["label"])

    def test_pause_reason_allowlist(self):
        for reason, expected in [(None, None), ("", None), ("payment_past_due", "payment_past_due"),
                                 ("private-response-detail", "unknown"), ({"secret": "hidden"}, "unknown")]:
            with self.subTest(reason=reason):
                self.assertEqual(self.probe(usage_window=NS(gauges=[], paused_reason=reason))["pausedReason"], expected)

    def test_maximum_envelope_stays_inside_process_output_bound(self):
        gauges = [self.gauge(id="x" * 62 + str(i), scope="top_tier", label="𐐀" * 80) for i in range(40)]
        value = self.probe(usage_window=NS(gauges=gauges))
        self.assertEqual(len(value["gauges"]), 32)
        self.assertLess(len(json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()), 16 * 1024)

    def test_empty_or_unreadable_gauges_are_empty(self):
        for gauges in [None, [], {}, "not-a-list"]:
            with self.subTest(gauges=gauges):
                self.assertEqual(self.probe(usage_window=NS(gauges=gauges))["gauges"], [])


if __name__ == "__main__":
    unittest.main()
