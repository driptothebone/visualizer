#!/usr/bin/env python3
"""Exercise production Keychain queries with intercepted OS calls, never live credentials."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
BACKEND = ROOT / "visualizer/visualizer/ClaudeVisualizer/Services/LoginKeychainSecretItem.swift"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-products", type=Path, required=True)
    parser.add_argument("--scratch-root", type=Path, required=True)
    args = parser.parse_args()
    products = args.build_products.resolve()
    scratch = args.scratch_root.resolve()
    core = products / "ClaudeVisualizerCore.o"
    search = products / "VisualizerSearch.o"
    assert core.is_file(), "build-products must contain the existing Core object"
    assert search.is_file(), "build-products must contain Core's VisualizerSearch dependency"
    # The fixture shadows all Security entrypoints in this module. Refuse to
    # execute if production ever bypasses those interceptions with qualification.
    source = BACKEND.read_text()
    assert "Security.Sec" not in source
    for call in ("SecItemCopyMatching", "SecItemUpdate", "SecItemAdd", "SecItemDelete", "SecKeychainGetUserInteractionAllowed", "SecKeychainSetUserInteractionAllowed"):
        assert f"func {call}(" in Path(__file__).with_name("KeychainStartupTests.swift").read_text()
    env = dict(os.environ, TMPDIR=str(scratch))
    # Typecheck against Apple's actual function signatures as well as the
    # intercepted fixture, so the doubles cannot conceal an SDK mismatch.
    subprocess.run(["swiftc", "-typecheck", "-I", str(products), str(BACKEND)], cwd=ROOT, env=env, check=True)
    with tempfile.TemporaryDirectory(prefix="keychain-startup-", dir=scratch) as folder:
        binary = Path(folder) / "keychain-startup-tests"
        subprocess.run([
            "swiftc", "-parse-as-library", "-I", str(products),
            str(Path(__file__).with_name("KeychainStartupTests.swift")),
            str(BACKEND), str(core), str(search), "-lsqlite3", "-o", str(binary)
        ], cwd=ROOT, env=env, check=True)
        subprocess.run([str(binary)], cwd=ROOT, env=env, check=True, timeout=15)


if __name__ == "__main__":
    main()
