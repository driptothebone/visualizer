#!/usr/bin/env python3
"""Run actual native model/export sources; no launch, install or live state."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "visualizer/visualizer/ClaudeVisualizer"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-products", type=Path, required=True)
    parser.add_argument("--scratch-root", type=Path, required=True)
    args = parser.parse_args()
    products = args.build_products.resolve()
    core = products / "ClaudeVisualizerCore.o"
    if not core.is_file():
        parser.error("build-products must contain the built core object and resources")
    # SwiftPM resources are resolved relative to the binary's products directory.
    fd, name = tempfile.mkstemp(prefix="context-capacity-native-", dir=products)
    os.close(fd)
    binary = Path(name)
    env = dict(os.environ, TMPDIR=str(args.scratch_root.resolve()))
    try:
        subprocess.run([
            "swiftc", "-parse-as-library", "-I", str(products),
            str(Path(__file__).with_name("ContextCapacityTests.swift")),
            str(APP / "Models/Session.swift"),
            str(APP / "Services/ExternalStateExporter.swift"),
            str(APP / "Services/BlobWorldProcessState.swift"),
            str(core), "-lsqlite3", "-o", str(binary)
        ], cwd=ROOT, env=env, check=True)
        with tempfile.TemporaryDirectory(prefix="context-capacity-state-", dir=args.scratch_root) as fixture:
            subprocess.run([str(binary), fixture], cwd=ROOT, env=env, check=True)
        for name in ("SessionRowView.swift", "DetailSessionRowView.swift"):
            text = (APP / "Views" / name).read_text()
            assert "usage.contextUsageFraction != nil" in text
            assert "session.contextCapacitySource == .estimated" in text
            assert '"Context capacity unavailable"' in text
        compact = (APP / "Views/CompactSessionRowView.swift").read_text()
        assert 'guard session.usage?.contextUsageFraction != nil else { return "--" }' in compact
        assert "session.contextCapacitySource == .estimated" in compact
        peer = (APP / "Views/PeerSessionsView.swift").read_text()
        assert 'if session.provider == "codex", session.contextFraction == nil { return .secondary }' in peer
        assert '.opacity(session.provider == "codex" && session.contextFraction == nil ? 0 : 1)' in peer
        scanner = (APP / "Services/SessionScanner.swift").read_text()
        assert "session.contextWindowLimitHint = state.contextWindowLimit" in scanner
        assert "contextCapacitySource: child.contextCapacitySource" in scanner
        notification = (APP / "Services/NotificationManager.swift").read_text()
        assert "session.contextCapacitySource == .estimated ? nil : session.usage?.contextUsageFraction" in notification
        for language in ("en", "fr"):
            copy = (ROOT / f"Sources/ClaudeVisualizerCore/Localizations/{language}.lproj/Localizable.strings").read_text()
            assert '"Est." = ' in copy
            assert '"Context capacity unavailable" = ' in copy
            assert '"Estimated context capacity — registered model maximum, not an observed session limit" = ' in copy
        print("PASS: native context/estimate gates, EN/FR copy, scanner and notification source assertions (not UI rendering)")
    finally:
        binary.unlink(missing_ok=True)


if __name__ == "__main__":
    main()
