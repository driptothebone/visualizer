"""Source boundaries for removed 1.5.0 features (not runtime replacements)."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class RemovedFeaturesTests(unittest.TestCase):
    def test_fleet_residue_is_not_in_dashboard_or_shipping_sources(self):
        paths = [ROOT / "dashboard/contract_check.py", ROOT / "dashboard/test_server.py",
                 ROOT / "dashboard/test_web_browser.mjs", ROOT / "dashboard/test_web_fixes_browser.mjs",
                 ROOT / "visualizer/visualizer/Info.plist"]
        paths += list((ROOT / "Sources").rglob("*.swift"))
        paths += list((ROOT / "visualizer/visualizer/ClaudeVisualizer").rglob("*.swift"))
        for path in paths:
            with self.subTest(path=str(path.relative_to(ROOT))):
                self.assertNotRegex(path.read_text(), r"(?i)(/api/fleet|#fleet|vz1 fleet|fleetParseISO8601)")
        for name in ["test_web_browser.mjs", "test_web_fixes_browser.mjs"]:
            self.assertIn("locator('#usage')", (ROOT / "dashboard" / name).read_text())

    def test_python_codex_probe_has_no_remaining_consumers(self):
        # Removed in de72f76; native quota readers remain the only authority.
        self.assertFalse((ROOT / "Sources/ClaudeVisualizerCore/HermesCodexReadOnlyProbe.swift").exists())
        for relative in ["dashboard/server.py", "dashboard/test_server.py"]:
            text = (ROOT / relative).read_text()
            for symbol in ["HermesCodexReadOnlyProbe", "hermes_codex_probe", "auth.json", "chatgpt.com/backend-api"]:
                self.assertFalse(symbol in text, f"{relative}: legacy probe consumer {symbol}")
        self.assertTrue((ROOT / "Sources/ClaudeVisualizerCore/HermesCodexQuotaReader.swift").exists())

    def test_web_comments_describe_live_conversations_not_display_roster(self):
        page = (ROOT / "dashboard/index.html").read_text()
        for obsolete in ["HermesRosterRules.isEngaged", "hides the idle roster", "P01, a working Hermes profile"]:
            self.assertFalse(obsolete in page, f"obsolete display-era comment: {obsolete}")

    def test_parked_widget_has_no_background_export(self):
        scanner = (ROOT / "visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift").read_text()
        for symbol in ["exportWidgetSnapshot", "lastWidgetSnapshot", "WidgetCenter", "import WidgetKit"]:
            self.assertFalse(symbol in scanner, f"parked widget still has live work: {symbol}")

    def test_shipping_web_has_no_profile_directory_fragments(self):
        page = (ROOT / "dashboard/index.html").read_text().lower()
        for provider in ("hermes", "claude"):
            self.assertNotIn(f".{provider}", page)


if __name__ == "__main__":
    unittest.main()
