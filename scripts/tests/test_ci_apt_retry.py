"""The Linux CI apt step retries a mirror mid-sync and still fails on a real package problem.

Runs the step's own `run:` block from .github/workflows/ci.yml under `sh -e` (the
default shell of a container job) with a fake `apt-get` and `sleep` first on PATH.
"""
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[2]
STEP_NAME = "Install collector and test dependencies"

FAKE_APT = """#!/bin/sh
# Each call takes the next outcome from $FAKE_APT_PLAN: "ok", or an exit code.
n=$(($(wc -l < "$FAKE_APT_LOG") + 1))
echo "$1" >> "$FAKE_APT_LOG"
outcome=$(sed -n "${n}p" "$FAKE_APT_PLAN")
[ "${outcome:-ok}" = ok ] && exit 0
echo "E: fake failure for apt-get $1" >&2
exit "$outcome"
"""

FAKE_SLEEP = """#!/bin/sh
echo "$1" >> "$FAKE_SLEEP_LOG"
"""


def step_script():
    """Return the dedented `run: |` block of the apt step, and its step lines."""
    lines = (ROOT / ".github/workflows/ci.yml").read_text().splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == f"- name: {STEP_NAME}")
    step_indent = len(lines[start]) - len(lines[start].lstrip())
    step = [lines[start]]
    for line in lines[start + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= step_indent:
            break
        step.append(line)
    run = next(i for i, line in enumerate(step) if line.strip() == "run: |")
    key_indent = len(step[run]) - len(step[run].lstrip())
    body = []
    for line in step[run + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= key_indent:
            break
        body.append(line)
    return textwrap.dedent("\n".join(body)) + "\n", step


class CIAptRetryTests(unittest.TestCase):
    def run_step(self, plan):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            for name, text in [("apt-get", FAKE_APT), ("sleep", FAKE_SLEEP)]:
                path = bin_dir / name
                path.write_text(text)
                path.chmod(stat.S_IRWXU)
            (tmp / "plan").write_text("".join(f"{outcome}\n" for outcome in plan))
            (tmp / "apt.log").write_text("")
            (tmp / "sleep.log").write_text("")
            script = tmp / "step.sh"
            script.write_text(step_script()[0])
            env = dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
                       FAKE_APT_PLAN=str(tmp / "plan"), FAKE_APT_LOG=str(tmp / "apt.log"),
                       FAKE_SLEEP_LOG=str(tmp / "sleep.log"))
            result = subprocess.run(["sh", "-e", str(script)], env=env, capture_output=True,
                                    text=True, timeout=60)
            calls = (tmp / "apt.log").read_text().split()
            sleeps = (tmp / "sleep.log").read_text().split()
            return result, calls, sleeps

    def test_step_runs_in_the_default_shell_with_the_same_packages(self):
        script, step = step_script()
        self.assertFalse(any(line.strip().startswith("shell:") for line in step),
                         "the test runs the step under sh -e, the container job's default shell")
        self.assertIn("apt-get install -y --no-install-recommends libsqlite3-dev zlib1g-dev python3 zstd",
                      script)

    def test_first_try_success_does_not_wait(self):
        result, calls, sleeps = self.run_step(["ok", "ok"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["update", "install"])
        self.assertEqual(sleeps, [])

    def test_mirror_sync_failure_of_update_is_retried(self):
        # "File has unexpected size ... Mirror sync in progress?" makes apt-get update exit 100.
        result, calls, sleeps = self.run_step([100, "ok", "ok"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["update", "update", "install"])
        self.assertEqual(len(sleeps), 1)

    def test_404_from_install_is_retried_with_a_fresh_update(self):
        result, calls, sleeps = self.run_step(["ok", 100, "ok", 100, "ok", "ok"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["update", "install"] * 3)
        self.assertEqual(len(sleeps), 2)
        self.assertTrue(all(int(seconds) > 0 for seconds in sleeps), sleeps)

    def test_real_package_problem_fails_after_three_tries(self):
        result, calls, sleeps = self.run_step(["ok", 100] * 4)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["update", "install"] * 3)
        self.assertEqual(len(sleeps), 2, "no wait after the last try")
        self.assertIn("failed after 3 tries", result.stdout)

    def test_update_that_never_recovers_fails_without_installing(self):
        result, calls, sleeps = self.run_step([100] * 4)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["update"] * 3)
        self.assertEqual(len(sleeps), 2)


if __name__ == "__main__":
    unittest.main()
