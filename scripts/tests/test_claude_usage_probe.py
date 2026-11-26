"""Execute the production Python probe with every credential/network seam inert."""
from email.message import Message
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import unittest
from types import SimpleNamespace
import urllib.error
# Load urllib.request before probe() patches sys.platform to 'darwin': an
# import under that patch needs _scproxy, which exists only on macOS python3.
import urllib.request  # noqa: F401
from unittest.mock import patch

SOURCE = Path(__file__).resolve().parents[2] / 'Sources/ClaudeVisualizerCore/ClaudeReadOnlyUsageProbe.swift'
SYNTHETIC = {'claudeAiOauth': {'accessToken': 'inert-fixture', 'expiresAt': 9999999999999}}


def probe(codes=(44,), credential=None, response=None):
    script = SOURCE.read_text().split('#"""', 1)[1].rsplit('"""#', 1)[0]
    calls = []
    def security(*args, **kwargs):
        code = codes[min(len(calls), len(codes) - 1)]
        calls.append(kwargs)
        if code == 'timeout':
            raise subprocess.TimeoutExpired('fixture', 0)
        return SimpleNamespace(returncode=code, stdout=b'')
    def file_open(*args, **kwargs):
        if credential == 'blocked':
            raise PermissionError('must not escape')
        if credential is None:
            raise FileNotFoundError()
        return io.BytesIO(json.dumps(credential).encode())
    def network(*args, **kwargs):
        if isinstance(response, int):
            raise urllib.error.HTTPError('https://fixture.invalid', response, 'private-detail', Message(), None)
        if response == 'timeout':
            raise TimeoutError('private-detail')
        if response == 'transport':
            raise urllib.error.URLError('private-detail')
        if not isinstance(response, dict):
            raise AssertionError('unexpected network')
        return io.BytesIO(json.dumps(response).encode())
    output = io.StringIO()
    with patch.dict(os.environ, {'HOME': '/fixture-user', 'CLAUDE_HOME': '/fixture'}, clear=True), \
         patch('builtins.open', file_open), patch('os.setsid'), \
         patch('os.path.isfile', return_value=True), patch('sys.platform', 'darwin'), \
         patch('subprocess.run', security), \
         patch('urllib.request.build_opener', return_value=SimpleNamespace(open=network)), \
         contextlib.redirect_stdout(output):
        try:
            exec(compile(script, '<production-probe>', 'exec'), {})
        except SystemExit as exc:
            assert exc.code == 0
    assert len(calls) <= 4
    return json.loads(output.getvalue())


class ClaudeUsageProbeTests(unittest.TestCase):
    def test_blocked_is_not_signed_out(self):
        self.assertEqual(probe((36, 36, 44, 44)), {'ok': False, 'reason': 'access_blocked'})
        self.assertEqual(probe(credential='blocked')['reason'], 'access_blocked')

    def test_timeout_is_not_signed_out(self):
        self.assertEqual(probe(('timeout',))['reason'], 'timeout')

    def test_absent_and_expired_are_distinct(self):
        self.assertEqual(probe()['reason'], 'absent')
        self.assertEqual(probe(credential={'claudeAiOauth': {'accessToken': 'inert', 'expiresAt': 1}})['reason'], 'expired')

    def test_http_and_transport_are_bounded_and_private(self):
        for response, reason in [(401, 'http_401'), (403, 'http_refused'), (500, 'http_refused'), ('timeout', 'timeout'), ('transport', 'transport')]:
            with self.subTest(response=response):
                self.assertEqual(probe(credential=SYNTHETIC, response=response), {'ok': False, 'reason': reason})

    def test_true_zero_and_partial_success_are_preserved(self):
        result = probe(credential=SYNTHETIC, response={'five_hour': {'utilization': 0, 'resets_at': '2099-01-01T00:00:00Z'}, 'secret': 'never-export'})
        self.assertTrue(result['ok'])
        self.assertEqual(result['five_hour']['utilization'], 0)
        self.assertIsNone(result['seven_day'])
        self.assertNotIn('secret', result)


if __name__ == '__main__':
    unittest.main()
