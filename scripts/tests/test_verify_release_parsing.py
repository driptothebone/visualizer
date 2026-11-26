"""Focused regression tests for the parsing gates in scripts/verify-release.sh.

Both were deterministic false negatives against the Plan 13 candidate
`visualizer-1.0-2-20260921T000339Z-7154504`:

1. `otool -L` prints one header line PER ARCHITECTURE for a universal binary, so
   `tail -n +2` left the second architecture's header to be tested as a
   dependency.
2. A correctly ad-hoc-signed bundle always carries
   `Contents/_CodeSignature/CodeResources`, which the DMG member allowlist
   rejected as "stray" while the same script required `codesign --verify`.

3. The signer gate: ad-hoc by default, or exactly the self-signed publisher
   identity named by VISUALIZER_SIGN_IDENTITY (never an Apple chain).

These tests exercise the gates directly. They are hermetic: `otool` is stubbed
with a fixture and the bundle shapes are synthetic directories. Nothing is
built, signed, installed, launched, packaged or published.

Run:
    PYTHONDONTWRITEBYTECODE=1 python3 -m unittest scripts.tests.test_verify_release_parsing -v
"""
import os
import shlex
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
VERIFIER = REPO_ROOT / "scripts" / "verify-release.sh"

# `$0` is set to `_` by the runner, so the verifier's own test hook (it returns
# early when it is sourced rather than executed) defines the gates and runs no
# verification. Each harness prints the gate's status and detail.
DYLIBS_HARNESS = r"""
set -uo pipefail
. "$1"
detail="$(dylib_gate "$2")"
printf '%s\n%s\n' "$?" "$detail"
"""

SIGNATURE_HARNESS = r"""
set -uo pipefail
. "$1"
detail="$(signature_directory_gate "$2")"
printf '%s\n%s\n' "$?" "$detail"
"""


def dependency(path):
    """One `otool -L` dependency line, tab-indented exactly as otool prints it."""
    return f"\t{path} (compatibility version 0.0.0, current version 0.0.0)"


class VerifyReleaseParsingTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.bindir = self.root / "bin"
        self.bindir.mkdir()
        self.fixture = self.root / "otool-output.txt"
        self.fixture.write_text("")
        self.stub_otool(f"#!/bin/bash\nexec cat {shlex.quote(str(self.fixture))}\n")
        self.env = dict(os.environ,
                        PATH=f"{self.bindir}:{os.environ['PATH']}",
                        PYTHONDONTWRITEBYTECODE="1")

    def test_cli_bundle_gate(self):
        bundle = self.root / "visualizer.app"
        resources = bundle / "Contents" / "Resources"
        resources.mkdir(parents=True)
        cli = resources / "visualizer-api"
        lipo = self.bindir / "lipo"
        lipo.write_text("#!/bin/sh\nprintf 'arm64 x86_64\\n'\n")
        lipo.chmod(0o755)
        harness = '. "$1"; cli_bundle_gate "$2"; printf "%s\\n" "$?"'
        def gate():
            return self.run_gate(harness, str(bundle))[0]
        self.assertNotEqual(gate(), "0", "missing CLI")
        cli.write_text("synthetic executable fixture")
        self.assertNotEqual(gate(), "0", "non-executable CLI")
        cli.chmod(0o755)
        self.assertEqual(gate(), "0", "both architectures")
        lipo.write_text("#!/bin/sh\nprintf 'arm64\\n'\n")
        self.assertNotEqual(gate(), "0", "wrong architecture")
        lipo.write_text("#!/bin/sh\nexit 1\n")
        self.assertNotEqual(gate(), "0", "unreadable architectures")
        cli.unlink()
        cli.symlink_to(lipo)
        self.assertNotEqual(gate(), "0", "symlink CLI")

    # ------------------------------------------------------------- helpers ---
    def stub_otool(self, script):
        stub = self.bindir / "otool"
        stub.write_text(script)
        stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
        self.addCleanup(stub.unlink, missing_ok=True)

    def otool_prints(self, text):
        self.fixture.write_text(text)

    def run_gate(self, harness, *args):
        proc = subprocess.run(["/bin/bash", "-c", harness, "_", str(VERIFIER), *args],
                              capture_output=True, text=True, env=self.env, cwd=REPO_ROOT)
        self.assertEqual(proc.returncode, 0, f"harness failed: {proc.stderr}")
        lines = proc.stdout.splitlines()
        return lines[0], (lines[1] if len(lines) > 1 else "")

    def dylib_gate(self, otool_output):
        self.otool_prints(otool_output)
        return self.run_gate(DYLIBS_HARNESS, str(self.root / "visualizer"))

    def signature_gate(self, bundle):
        return self.run_gate(SIGNATURE_HARNESS, str(bundle))

    def make_bundle(self, members):
        """A synthetic .app whose Contents/_CodeSignature holds `members`."""
        app = self.root / "visualizer.app"
        signature = app / "Contents" / "_CodeSignature"
        signature.mkdir(parents=True, exist_ok=True)
        for name in members:
            target = signature / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text("x")
        return app

    # ------------------------------------------- defect 1: otool headers ---
    def test_universal_headers_for_every_architecture_are_discarded(self):
        """The exact candidate shape: two arch headers, system libraries only."""
        exe = str(self.root / "visualizer.app/Contents/MacOS/visualizer")
        self.otool_prints("\n".join([
            f"{exe} (architecture x86_64):",
            dependency("/usr/lib/libsqlite3.dylib"),
            dependency("/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation"),
            f"{exe} (architecture arm64):",
            dependency("/usr/lib/libsqlite3.dylib"),
            dependency("/usr/lib/swift/libswiftCore.dylib"),
        ]) + "\n")
        status, detail = self.run_gate(DYLIBS_HARNESS, str(self.root / "visualizer"))
        self.assertEqual(status, "0", f"second-architecture header leaked: {detail}")
        self.assertEqual(detail, "4 entries, every architecture",
                         "both architectures' dependencies must be in the inventory")

    def test_thin_binary_header_is_discarded(self):
        exe = str(self.root / "visualizer")
        self.otool_prints("\n".join([
            f"{exe}:",
            dependency("/usr/lib/libSystem.B.dylib"),
            dependency("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"),
        ]) + "\n")
        status, detail = self.run_gate(DYLIBS_HARNESS, exe)
        self.assertEqual(status, "0", detail)
        self.assertEqual(detail, "2 entries, every architecture")

    def test_non_system_dependency_in_a_later_architecture_is_rejected(self):
        exe = str(self.root / "visualizer")
        self.otool_prints("\n".join([
            f"{exe} (architecture x86_64):",
            dependency("/usr/lib/libSystem.B.dylib"),
            f"{exe} (architecture arm64):",
            dependency("/opt/homebrew/lib/libbad.dylib"),
        ]) + "\n")
        status, detail = self.run_gate(DYLIBS_HARNESS, exe)
        self.assertEqual(status, "1")
        self.assertIn("/opt/homebrew/lib/libbad.dylib", detail)

    def test_bundled_loader_and_executable_paths_are_rejected(self):
        exe = str(self.root / "visualizer")
        for bundled in ["@loader_path/../Frameworks/libevil.dylib",
                        "@executable_path/../Frameworks/libevil.dylib",
                        "librelative.dylib",
                        "/opt/private/libsniff.dylib"]:
            with self.subTest(bundled=bundled):
                self.otool_prints("\n".join([
                    f"{exe} (architecture x86_64):",
                    dependency("/usr/lib/libSystem.B.dylib"),
                    f"{exe} (architecture arm64):",
                    dependency(bundled),
                ]) + "\n")
                status, detail = self.run_gate(DYLIBS_HARNESS, exe)
                self.assertEqual(status, "1", f"{bundled} was not rejected")
                self.assertIn(bundled, detail)

    def test_rpath_entry_is_tolerated_exactly_as_the_checked_in_allowlist_states(self):
        """Boundary pin, not an endorsement.

        The reviewed allowlist tolerates `@rpath/`, and the sealed candidate has
        no `@rpath` entry at all (see dylib-inventory-proof.txt), so nothing hides
        behind it. The policy is unchanged by this fix; it is pinned here so that
        a later change to it has to be deliberate.
        """
        exe = str(self.root / "visualizer")
        self.otool_prints("\n".join([
            f"{exe} (architecture x86_64):",
            dependency("@rpath/libvetted.dylib"),
            f"{exe} (architecture arm64):",
            dependency("@rpath/libvetted.dylib"),
        ]) + "\n")
        status, detail = self.run_gate(DYLIBS_HARNESS, exe)
        self.assertEqual(status, "0", detail)

    def test_unrecognised_otool_shape_fails_closed(self):
        """A drifted header line is kept as a dependency and fails the gate."""
        exe = str(self.root / "visualizer")
        self.otool_prints("\n".join([
            f"{exe} (architecture x86_64):",
            dependency("/usr/lib/libSystem.B.dylib"),
            f"{exe} (architecture arm64)",   # no trailing colon: unrecognised
        ]) + "\n")
        status, detail = self.run_gate(DYLIBS_HARNESS, exe)
        self.assertEqual(status, "1", "an unrecognised otool shape must not pass")
        self.assertIn(exe, detail)

    def test_unreadable_inventory_is_a_failure_not_a_silent_pass(self):
        for description, script in [("no output", "#!/bin/bash\nexit 1\n"),
                                    ("empty output", "#!/bin/bash\nexit 0\n")]:
            with self.subTest(description=description):
                self.stub_otool(script)
                status, detail = self.dylib_gate("")
                self.assertEqual(status, "2", f"{description} must fail closed")
                self.assertEqual(detail, "")

    # ------------------------------- defect 2: _CodeSignature/CodeResources ---
    def test_adhoc_signed_bundle_signature_directory_is_accepted(self):
        bundle = self.make_bundle(["CodeResources"])
        status, detail = self.signature_gate(bundle)
        self.assertEqual(status, "0", detail)
        self.assertEqual(detail, "")

    def test_unexpected_signature_members_are_rejected(self):
        for stray in ["CodeResources.bak", "evil.dylib", "nested/inner", "sub/dir/file"]:
            with self.subTest(stray=stray):
                bundle = self.make_bundle(["CodeResources", stray])
                status, detail = self.signature_gate(bundle)
                self.assertEqual(status, "2", f"{stray} was not rejected")
                self.assertIn(stray, detail)

    def test_missing_or_nonregular_code_resources_is_rejected(self):
        missing = self.root / "missing.app/Contents"
        missing.mkdir(parents=True)
        self.assertEqual(self.signature_gate(self.root / "missing.app")[0], "1")

        directory = self.root / "dir.app"
        (directory / "Contents/_CodeSignature/CodeResources").mkdir(parents=True)
        self.assertEqual(self.signature_gate(directory)[0], "1")

        empty = self.root / "empty.app"
        (empty / "Contents/_CodeSignature").mkdir(parents=True)
        self.assertEqual(self.signature_gate(empty)[0], "1")

    # ------------------------------------------------ signer identity gate ---
    def identity_gate(self, details, expected):
        harness = '. "$1"; detail="$(signature_identity_gate "$2" "$3")"; printf "%s\\n%s\\n" "$?" "$detail"'
        return self.run_gate(harness, details, expected)

    ADHOC = "Identifier=com.driptothebone.visualizer\nSignature=adhoc\nTeamIdentifier=not set\n"
    PUBLISHER = ("Identifier=com.driptothebone.visualizer\nSignature size=2120\n"
                 "Authority=driptothebone Code Signing\nTeamIdentifier=not set\n")
    APPLE_CHAIN = ("Signature size=9000\nAuthority=Developer ID Application: Someone (ABCDE12345)\n"
                   "Authority=Developer ID Certification Authority\nAuthority=Apple Root CA\n")

    def test_default_identity_requires_an_adhoc_signature(self):
        self.assertEqual(self.identity_gate(self.ADHOC, "-")[0], "0")
        status, detail = self.identity_gate(self.PUBLISHER, "-")
        self.assertEqual(status, "1")
        self.assertIn("driptothebone Code Signing", detail)

    def test_publisher_identity_requires_exactly_that_self_signed_certificate(self):
        name = "driptothebone Code Signing"
        self.assertEqual(self.identity_gate(self.PUBLISHER, name)[0], "0")
        self.assertEqual(self.identity_gate(self.ADHOC, name)[0], "1", "an ad-hoc build is not the publisher build")
        self.assertEqual(self.identity_gate(self.APPLE_CHAIN, name)[0], "1", "an Apple chain is not self-signed")
        self.assertEqual(self.identity_gate(self.PUBLISHER, "Someone Else")[0], "1", "a different signer")
        self.assertEqual(self.identity_gate("code object is not signed at all\n", name)[0], "1", "unsigned")

    def test_release_identity_defaults_to_adhoc_and_labels_the_publisher_truthfully(self):
        identity = REPO_ROOT / "scripts" / "release-identity.sh"
        harness = '. "$1"; printf "%s\\n" "$VISUALIZER_SIGNING_LABEL"; visualizer_codesign_sign_args | tr "\\n" " "'
        def run(**extra):
            env = {k: v for k, v in self.env.items() if not k.startswith("VISUALIZER_SIGN_")}
            env.update(extra)
            proc = subprocess.run(["/bin/bash", "-c", harness, "_", str(identity)],
                                  capture_output=True, text=True, env=env)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            return proc.stdout.splitlines()
        label, args = run()
        self.assertEqual(label, "ad-hoc signed, unnotarized")
        self.assertEqual(args.strip(), "--sign -")
        label, args = run(VISUALIZER_SIGN_IDENTITY="driptothebone Code Signing",
                          VISUALIZER_SIGN_KEYCHAIN="/synthetic/publisher.keychain-db")
        self.assertEqual(label, "signed by driptothebone (self-signed), unnotarized")
        self.assertEqual(args.strip(), "--sign driptothebone Code Signing --timestamp=none "
                                       "--keychain /synthetic/publisher.keychain-db")
        self.assertTrue(label.endswith("unnotarized"))
        for claim in ["developer id", "apple"]:
            self.assertNotIn(claim, label.lower())

    # ------------------------------------------------------------- wiring ---
    def test_verifier_check_sites_use_the_gates_and_keep_other_member_rules(self):
        text = VERIFIER.read_text()
        self.assertIn('DYLIBS="$(dylib_gate "$EXE")"', text)
        self.assertIn('SIGNATURE_GATE="$(signature_directory_gate "$APP_IN_DMG")"', text)
        self.assertIn('signature_identity_gate "$(codesign -dv --verbose=4 "$signed" 2>&1)" "$VISUALIZER_SIGN_IDENTITY"', text)
        # The unrelated private members must still be refused, not folded into
        # the signature allowance.
        self.assertIn("for nested in Contents/PlugIns Contents/embedded.provisionprofile; do",
                      text)


if __name__ == "__main__":
    unittest.main()
