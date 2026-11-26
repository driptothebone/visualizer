#!/usr/bin/env python3
"""Focused regression checks for installer and capture-hook write boundaries."""

import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import textwrap
import threading


ROOT = Path(__file__).resolve().parent.parent
CAPTURE = ROOT / "scripts" / "capture-rates.sh"
MERGE = ROOT / "scripts" / "merge-status-line.py"
HOOK_PROVISIONER = ROOT / "visualizer/visualizer/ClaudeVisualizer/Services/HookProvisioner.swift"
HOOK_COMMAND = 'bash "$HOME/Library/Application Support/visualizer/capture-rates.sh"'


def run_capture(home: Path, payload: bytes) -> None:
    subprocess.run(
        ["/bin/bash", str(CAPTURE)],
        input=payload,
        env={**os.environ, "HOME": str(home)},
        check=True,
    )


def test_capture_script_sync() -> None:
    source = HOOK_PROVISIONER.read_text(encoding="utf-8")
    match = re.search(r'private static let captureScript = """\n(.*?)\n    """', source, re.S)
    assert match, "embedded captureScript not found"
    embedded = textwrap.dedent(match.group(1))
    if not embedded.endswith("\n"):
        embedded += "\n"
    assert embedded == CAPTURE.read_text(encoding="utf-8"), "embedded capture script drifted"


def test_capture_ids_and_atomic_reads(temp: Path) -> None:
    valid = json.dumps({"session_id": "safe-session_42", "rate_limits": {"n": 1}}).encode()
    run_capture(temp, valid)
    visualizer = temp / "Library/Application Support/visualizer"
    valid_path = visualizer / "rate-limits-safe-session_42.json"
    assert valid_path.read_bytes() == valid
    assert stat.S_IMODE(valid_path.stat().st_mode) == 0o600

    unsafe_id = "../../outside/path"
    unsafe = json.dumps({"session_id": unsafe_id, "rate_limits": {}}).encode()
    run_capture(temp, unsafe)
    digest = hashlib.sha256(json.dumps(unsafe_id).encode()).hexdigest()[:32]
    assert (visualizer / f"rate-limits-encoded-{digest}.json").read_bytes() == unsafe
    assert not (temp / "outside").exists(), "unsafe session id escaped the visualizer directory"

    missing = json.dumps({"rate_limits": {"n": 2}}).encode()
    run_capture(temp, missing)
    assert (visualizer / "rate-limits-unknown.json").read_bytes() == missing
    before = set(visualizer.iterdir())
    run_capture(temp, b"not-json")
    assert set(visualizer.iterdir()) == before, "malformed input should not create a snapshot"

    errors = []
    stop = threading.Event()

    def read_repeatedly() -> None:
        while not stop.is_set():
            try:
                json.loads(valid_path.read_bytes())
            except (json.JSONDecodeError, FileNotFoundError) as error:
                errors.append(error)
                stop.set()

    reader = threading.Thread(target=read_repeatedly)
    reader.start()
    try:
        for value in range(12):
            payload = json.dumps({
                "session_id": "safe-session_42",
                "rate_limits": {"value": value, "padding": "x" * 200_000},
            }).encode()
            run_capture(temp, payload)
    finally:
        stop.set()
        reader.join()
    assert not errors, f"concurrent reader observed a partial snapshot: {errors}"
    assert not list(visualizer.glob(".rate-limits-*.tmp")), "capture left temporary files behind"


def run_merge(path: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["/usr/bin/python3", str(MERGE), str(path), HOOK_COMMAND],
        text=True,
        capture_output=True,
        check=True,
    )


def test_settings_merge(temp: Path) -> None:
    missing = temp / "missing/.claude/settings.json"
    run_merge(missing)
    assert json.loads(missing.read_text())["statusLine"]["command"] == HOOK_COMMAND
    assert stat.S_IMODE(missing.stat().st_mode) == 0o600

    existing = temp / "existing/settings.json"
    existing.parent.mkdir()
    existing.write_text('{"theme": "dark"}\n')
    existing.chmod(0o640)
    run_merge(existing)
    merged = json.loads(existing.read_text())
    assert merged["theme"] == "dark" and merged["statusLine"]["command"] == HOOK_COMMAND
    assert stat.S_IMODE(existing.stat().st_mode) == 0o640

    legacy = temp / "legacy/settings.json"
    legacy.parent.mkdir()
    legacy.write_text(json.dumps({"statusLine": {"type": "command", "command": "bash ~/.claude/visualizer/capture-rates.sh"}}))
    run_merge(legacy)
    assert json.loads(legacy.read_text())["statusLine"]["command"] == HOOK_COMMAND

    malformed = temp / "malformed/settings.json"
    malformed.parent.mkdir()
    malformed.write_text("{broken")
    malformed_before = malformed.read_bytes()
    run_merge(malformed)
    assert malformed.read_bytes() == malformed_before

    custom = temp / "custom/settings.json"
    custom.parent.mkdir()
    custom_data = {"statusLine": {"type": "command", "command": "my-prompt.sh"}}
    custom.write_text(json.dumps(custom_data))
    custom_before = custom.read_bytes()
    run_merge(custom)
    assert custom.read_bytes() == custom_before

    malformed_status = temp / "malformed-status/settings.json"
    malformed_status.parent.mkdir()
    malformed_status.write_text(json.dumps({"statusLine": "do-not-clobber"}))
    malformed_status_before = malformed_status.read_bytes()
    run_merge(malformed_status)
    assert malformed_status.read_bytes() == malformed_status_before

    for directory in (missing.parent, existing.parent, malformed.parent, custom.parent):
        assert not list(directory.glob(".settings-*.tmp")), "settings merge left a temp file behind"


def main() -> None:
    test_capture_script_sync()
    with tempfile.TemporaryDirectory() as directory:
        temp = Path(directory)
        test_capture_ids_and_atomic_reads(temp)
        test_settings_merge(temp)
    print("Provisioning regression checks passed.")


if __name__ == "__main__":
    main()
