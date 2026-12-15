"""Catch quota fixture enum drift even when the standalone Mac build isn't run."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / 'Sources/ClaudeVisualizerCore'
STUBS = ROOT / 'Tests/QuotaHistoryTests/FixtureDependencies.swift'


def enum_cases(path, name):
    # These enums list their cases before any methods. Keep raw values and
    # associated types so a renamed wire value or changed payload also fails.
    code = re.sub(r'//[^\n]*', '', path.read_text())
    match = re.search(r'\benum\s+' + name + r'\b[^{]*\{([^{}]*)', code)
    if not match:
        raise AssertionError(f'Missing {name} in {path.name}')
    cases = set()
    for line in re.findall(r'^\s*case\s+([^\n]+)', match[1], re.MULTILINE):
        cases.update(item.strip() for item in line.split(',') if item.strip())
    if not cases:
        raise AssertionError(f'No cases found for {name} in {path.name}')
    return cases


class QuotaHistoryFixtureTests(unittest.TestCase):
    def test_stub_cases_match_production(self):
        for name, source in [
            ('SessionProvider', 'SessionPrimitives.swift'),
            ('SessionHealthPhase', 'OperationalRules.swift'),
            ('ContextCapacitySource', 'Usage.swift'),
            ('UsageCapacityProvider', 'UsageReportModels.swift'),
            ('HermesCodexQuotaFailure', 'HermesCodexQuotaReader.swift'),
            ('NousPortalProbeOutcome', 'NousPortalAccount.swift'),
        ]:
            with self.subTest(enum=name):
                self.assertEqual(enum_cases(CORE / source, name), enum_cases(STUBS, name))
