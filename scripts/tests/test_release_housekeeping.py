"""Synthetic installer fixtures and mock macOS commands; never a live install.

The script copy redirects its fixed destination, verifier and registration path.
All subprocesses are confined to disposable scratch fixtures, including Trash.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]


class ReleaseHousekeepingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.repo = self.root / "project"
        scripts = self.repo / "scripts"
        scripts.mkdir(parents=True)
        for name in ("install-release.sh", "release-identity.sh"):
            shutil.copyfile(REPO / "scripts" / name, scripts / name)
        self.app = self.root / "installed.app"
        installer = scripts / "install-release.sh"
        self.assertEqual(installer.read_text().count('APP_PATH="/Applications/my apps/visualizer.app"'), 1)
        self.assertEqual(installer.read_text().count('LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister"'), 1)
        installer.write_text(installer.read_text().replace(
            'APP_PATH="/Applications/my apps/visualizer.app"', f'APP_PATH="{self.app}"').replace(
            'LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister"',
            'LSREGISTER="/nonexistent/synthetic-lsregister"'))
        self.write(scripts / "verify-release.sh", '#!/bin/bash\nexit "${MOCK_VERIFY_FAIL:-0}"\n')
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.write(self.bin / "codesign", '#!/bin/bash\nif [ "$1" = --verify ]; then exit "${MOCK_SIGNATURE_FAIL:-0}"; fi\nprintf "Signature=adhoc\\n"\n')
        self.write(self.bin / "ditto", '#!/bin/bash\ncp -R "$1" "$2"\n')
        for cmd in ("pkill", "sleep", "open"):
            self.write(self.bin / cmd, "#!/bin/bash\nexit 0\n")
        self.trash = self.root / "mock-trash"
        self.trash.mkdir()
        self.write(self.bin / "osascript", '#!/bin/bash\nif [ "$1" = - ]; then mv "$2" "$MOCK_TRASH/pending"; fi\n')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("VISUALIZER_")}
        # The installer's inline python3 must not leave interpreter bytecode in
        # the fake HOME (macOS's Xcode python3 writes it to
        # ~/Library/Caches/com.apple.python). Only .pyc caching is off; every
        # file the script itself writes still shows in the tree checks.
        self.env.update(PATH=f"{self.bin}:{os.environ['PATH']}", HOME=str(self.root / "home"),
                        VISUALIZER_INSTALL_APPROVED="1", MOCK_TRASH=str(self.trash),
                        PYTHONDONTWRITEBYTECODE="1")
        self.candidate = self.bundle(self.root / "candidate.app", b"approved candidate")
        self.bundle(self.app, b"previous install")
        self.approval = self.root / "approval.md"
        self.approval.write_text(self.sha(self.candidate) + "\n")
        self.pending = self.root / ".release-output" / "visualizer" / "install" / "pending"

    def write(self, path, content):
        path.write_text(content)
        path.chmod(0o755)

    def bundle(self, path, content):
        exe = path / "Contents/MacOS/visualizer"
        exe.parent.mkdir(parents=True)
        exe.write_bytes(content)
        exe.chmod(0o755)
        return path

    def sha(self, app):
        return hashlib.sha256((app / "Contents/MacOS/visualizer").read_bytes()).hexdigest()

    def run_script(self, *args, **env):
        return subprocess.run(["/bin/bash", str(self.repo / "scripts/install-release.sh"),
                               *args, "--approval", str(self.approval)],
                              env=dict(self.env, **env), capture_output=True, text=True)

    def install(self, *args, **env):
        return self.run_script("--candidate", str(self.candidate), *args, **env)

    def assert_ok(self, proc):
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_portable_defaults_ignore_home_override_file(self):
        config = self.root / "home/.config/visualizer/release.env"
        config.parent.mkdir(parents=True)
        config.write_text(f'touch "{self.root}/sourced"\nVISUALIZER_EVIDENCE_ROOT_DEFAULT=/unmanaged\n')
        command = '. "$1"; printf "%s\\n" "$VISUALIZER_EVIDENCE_ROOT_DEFAULT"'
        proc = subprocess.run(["/bin/bash", "-c", command, "_", str(self.repo / "scripts/release-identity.sh")],
                              env=self.env, capture_output=True, text=True)
        self.assertEqual(proc.stdout.strip(), str(self.root / ".release-output/visualizer/evidence"))
        self.assertFalse((self.root / "sourced").exists())

    def test_explicit_defaults_override(self):
        proc = subprocess.run(["/bin/bash", "-c", '. "$1"; printf "%s" "$VISUALIZER_EVIDENCE_ROOT_DEFAULT"',
                               "_", str(self.repo / "scripts/release-identity.sh")],
                              env=dict(self.env, VISUALIZER_EVIDENCE_ROOT_DEFAULT="/explicit"), capture_output=True, text=True)
        self.assertEqual(proc.stdout, "/explicit")

    def test_dry_run_never_writes(self):
        before = sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*"))
        self.assert_ok(self.install("--dry-run"))
        self.assertEqual(before, sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*")))
        self.assertEqual(self.sha(self.app), hashlib.sha256(b"previous install").hexdigest())

    def test_dry_run_never_writes_with_apple_python_cache_prefix(self):
        # macOS's Xcode python3 caches bytecode under
        # ~/Library/Caches/com.apple.python; PYTHONPYCACHEPREFIX reproduces
        # that on any python3 so this check also runs off the Mac (#111).
        cache = self.root / "home/Library/Caches/com.apple.python"
        before = sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*"))
        self.assert_ok(self.install("--dry-run", PYTHONPYCACHEPREFIX=str(cache)))
        self.assertEqual(before, sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*")))
        self.assertFalse(cache.exists())

    def test_single_pending_slot_blocks_next_install(self):
        self.assert_ok(self.install())
        self.assertTrue((self.pending / "visualizer.app").is_dir())
        self.assertNotEqual(self.install().returncode, 0)
        self.assertEqual(list(self.pending.parent.iterdir()), [self.pending])

    def test_finalize_requires_gate_and_exact_approved_hash(self):
        self.assert_ok(self.install())
        self.assertNotEqual(self.run_script("--finalize", VISUALIZER_INSTALL_APPROVED="").returncode, 0)
        self.approval.write_text("not approved\n")
        self.assertNotEqual(self.run_script("--finalize").returncode, 0)
        self.assertTrue(self.pending.exists())

    def test_finalize_refuses_changed_install_or_invalid_signature(self):
        self.assert_ok(self.install())
        self.assertNotEqual(self.run_script("--finalize", MOCK_SIGNATURE_FAIL="1").returncode, 0)
        (self.app / "Contents/MacOS/visualizer").write_bytes(b"changed")
        self.approval.write_text(self.sha(self.app))
        self.assertNotEqual(self.run_script("--finalize").returncode, 0)
        self.assertTrue(self.pending.exists())

    def test_finalize_retires_only_generated_transaction_to_mock_trash(self):
        self.assert_ok(self.install())
        unrelated = self.pending.parent / "owner-file"
        unrelated.write_text("keep")
        approved = self.sha(self.app)
        self.assert_ok(self.run_script("--finalize", "--dry-run"))
        self.assertTrue(self.pending.exists())
        self.assert_ok(self.run_script("--finalize"))
        self.assertFalse(self.pending.exists())
        self.assertTrue((self.trash / "pending/visualizer.app").exists())
        self.assertTrue(unrelated.exists())
        self.assertTrue(self.candidate.exists())
        self.assertEqual(self.sha(self.app), approved)

    def test_finalize_refuses_symlink_unknown_member_or_outside_backup(self):
        self.assert_ok(self.install())
        sentinel = self.root / "protected"
        sentinel.write_text("keep")
        link = self.pending / "link"
        link.symlink_to(sentinel)
        self.assertNotEqual(self.run_script("--finalize").returncode, 0)
        link.unlink()
        unknown = self.pending / "unknown"
        unknown.write_text("keep")
        self.assertNotEqual(self.run_script("--finalize").returncode, 0)
        self.assertNotEqual(self.run_script("--finalize", "--backup", str(self.root)).returncode, 0)
        self.assertEqual(sentinel.read_text(), "keep")

    def test_rollback_requires_exact_old_hash_and_preserves_pending(self):
        self.assert_ok(self.install())
        old = self.pending / "visualizer.app"
        self.assertNotEqual(self.run_script("--rollback", "--backup", str(self.pending)).returncode, 0)
        self.approval.write_text(self.sha(old))
        self.assert_ok(self.run_script("--rollback", "--backup", str(self.pending)))
        self.assertEqual(self.sha(self.app), self.sha(old))
        self.assertTrue(self.pending.exists())
        self.assert_ok(self.run_script("--finalize"))

    def test_busy_transaction_refuses_mutating_actions(self):
        self.pending.parent.mkdir(parents=True)
        busy = self.pending.parent / ".operation-lock"
        busy.mkdir()
        old = self.sha(self.app)
        self.assertNotEqual(self.install().returncode, 0)
        self.assertEqual(self.sha(self.app), old)
        self.assertTrue(busy.exists())

    def test_finalize_refuses_installed_executable_symlink(self):
        self.assert_ok(self.install())
        exe = self.app / "Contents/MacOS/visualizer"
        exe.unlink()
        exe.symlink_to(self.candidate / "Contents/MacOS/visualizer")
        self.assertNotEqual(self.run_script("--finalize").returncode, 0)
        self.assertTrue(self.pending.exists())

    def test_finalize_refuses_added_file_inside_generated_bundle(self):
        self.assert_ok(self.install())
        extra = self.pending / "staged-visualizer.app/owner-note"
        extra.write_text("not a generated output")
        self.assertNotEqual(self.run_script("--finalize").returncode, 0)
        self.assertEqual(extra.read_text(), "not a generated output")

    def test_finalize_requires_the_complete_installed_bundle(self):
        resource = self.candidate / "Contents/Resources/example.txt"
        resource.parent.mkdir()
        resource.write_text("approved resource")
        self.assert_ok(self.install())
        installed_resource = self.app / "Contents/Resources/example.txt"
        installed_resource.write_text("changed resource, same executable")
        self.assertNotEqual(self.run_script("--finalize").returncode, 0)
        self.assertTrue(self.pending.exists())
        installed_resource.write_text("approved resource")
        extra = self.app / "unapproved-extra"
        extra.write_text("not part of the accepted bundle")
        self.assertNotEqual(self.run_script("--finalize").returncode, 0)
        self.assertTrue(self.pending.exists())
        extra.unlink()
        self.assert_ok(self.run_script("--finalize"))

    def test_failed_verification_keeps_installed_bytes(self):
        old = self.sha(self.app)
        self.assertNotEqual(self.install(MOCK_VERIFY_FAIL="1").returncode, 0)
        self.assertEqual(self.sha(self.app), old)


if __name__ == "__main__":
    unittest.main()
