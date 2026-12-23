"""Offline command-stub integration tests. No real signing, Keychain or upload.

All macOS tools (including security) are executable stubs; credentials are fake.
Run with TMPDIR set to an explicit scratch directory, never a live app path.
"""
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
IDENTITY = "Developer ID Application: Fixture Publisher (ABCDE12345)"
REQUEST = "12345678-1234-1234-1234-123456789abc"
# Built from parts so this exported file carries neither fragment itself.
ALLOWLISTED_VALUE = "." + "claude"
UNREVIEWED_PATH = "/" + "Users/fixture-person/src"

STUB = r'''
import json, os, pathlib, plistlib, shutil, sys
name = pathlib.Path(sys.argv[1]).name
a = sys.argv[2:]
env = os.environ
with open(env['STUB_LOG'], 'a') as f:
    f.write(json.dumps([name, *a]) + '\n')
root = pathlib.Path(env['FIXTURE_ROOT'])
identity = env.get('ACTUAL_IDENTITY', env['VISUALIZER_SIGN_IDENTITY'])
team = env.get('ACTUAL_TEAM', 'ABCDE12345')
if name == 'codesign':
    if '--force' in a:
        sys.exit(int(env.get('SIGN_FAIL', '0')))
    if '--verify' in a:
        if '-R' in a and not a[a.index('-R') + 1].startswith('=anchor apple generic'):
            print('inline requirement must start with = (otherwise codesign reads a file)', file=sys.stderr)
            sys.exit(2)
        sys.exit(int(env.get('TRUST_FAIL', '0')))
    if '--entitlements' in a:
        print(plistlib.dumps({'com.apple.security.cs.allow-jit': True} if env.get('BAD_ENTITLEMENTS') else {}).decode())
    else:
        cli = a[-1].endswith('visualizer-api')
        bad = env.get('BAD_CLI') and cli
        print('Authority=' + ('Wrong Signer' if bad else identity))
        print('Authority=Developer ID Certification Authority\nAuthority=Apple Root CA')
        print('TeamIdentifier=' + team)
        runtime = '0x0(none)' if env.get('NO_RUNTIME') else '0x10000(runtime)'
        print('CodeDirectory v=20500 size=100 flags=' + runtime)
        if not env.get('NO_TIMESTAMP'):
            print('Timestamp=Oct 23, 2026 at 10:00:00 AM')
elif name == 'lipo':
    thin = env.get('THIN') or pathlib.Path(a[-1]).name == env.get('THIN_EXECUTABLE')
    print('arm64' if thin else 'x86_64 arm64')
elif name == 'ditto':
    if '-c' in a:
        pathlib.Path(a[-1]).write_bytes(b'fake zip, never uploaded')
    else:
        src, dest = map(pathlib.Path, a)
        if src.is_dir(): shutil.copytree(src, dest, symlinks=True)
        else: shutil.copy2(src, dest)
elif name == 'xcrun':
    if a[0] == 'strip':
        exe = pathlib.Path(a[-1])
        if env.get('STRIP_FAIL'): sys.exit(1)
        if exe.name == 'visualizer' and '-x' not in a:
            # Local symbols kept by -S alone left the real app over 64 MiB.
            with exe.open('ab') as f: f.truncate(70697648)
    elif a[0] == 'notarytool':
        if env.get('MALFORMED_NOTARY'): print('not JSON'); sys.exit(0)
        if env.get('INFO_JSON') and a[1] == 'info': print(env['INFO_JSON']); sys.exit(0)
        if env.get('NOTARY_JSON'): print(env['NOTARY_JSON']); sys.exit(0)
        status = env.get('INFO_STATUS' if a[1] == 'info' else 'NOTARY_STATUS', 'Accepted')
        request = env.get('INFO_ID', '12345678-1234-1234-1234-123456789abc') if a[1] == 'info' else '12345678-1234-1234-1234-123456789abc'
        print(json.dumps({'id': request, 'status': status}))
    elif a[0] == 'stapler':
        sys.exit(int(env.get('STAPLE_FAIL' if a[1] == 'staple' else 'VALIDATE_FAIL', '0')))
elif name == 'spctl':
    sys.exit(int(env.get('ASSESS_FAIL', '0')))
elif name == 'security':
    if not env.get('MISSING_IDENTITY'):
        print('  1) FAKE_CERTIFICATE_HASH "' + identity + '"')
elif name == 'git':
    if 'rev-parse' in a: print('fixture-commit')
elif name == 'xcodebuild':
    if '-version' in a: print('Xcode fixture')
    else:
        app = pathlib.Path(a[a.index('-derivedDataPath') + 1]) / 'Build/Products/Release/visualizer.app'
        shutil.copytree(root / 'input.app', app, symlinks=True)
        if env.get('OVERSIZE'):
            with (app / 'Contents/Resources/large.bin').open('wb') as f:
                f.truncate(64 * 1024 * 1024 + 1)
elif name == 'swift':
    if '--version' in a: print('Swift fixture')
    elif '--show-bin-path' in a: print(root / 'cli')
    else:
        dest = root / 'cli'
        dest.mkdir(exist_ok=True)
        shutil.copy2(root / 'input.app/Contents/Resources/visualizer-api', dest / 'visualizer-api')
elif name in ('defaults', 'plutil'):
    key = a[2] if name == 'plutil' else a[-1]
    print({'CFBundleIdentifier': 'com.driptothebone.visualizer',
           'CFBundleShortVersionString': '1.5.38', 'CFBundleVersion': '1.5.38',
           'LSMinimumSystemVersion': '14.0'}.get(key, 'fixture'))
elif name == 'hdiutil':
    if a[0] == 'create':
        image = pathlib.Path(a[-1])
        image.write_bytes(b'fake dmg')
        shutil.copytree(a[a.index('-srcfolder') + 1], str(image) + '.fixture', symlinks=True)
    elif a[0] == 'attach':
        image = pathlib.Path(a[1])
        mount = pathlib.Path(a[a.index('-mountpoint') + 1])
        shutil.copytree(str(image) + '.fixture', mount, dirs_exist_ok=True, symlinks=True)
'''


class AppleDistributionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="apple-distribution-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.repo = self.root / "repo"
        self.scripts = self.repo / "scripts"
        self.scripts.mkdir(parents=True)
        for name in ("apple_distribution.py", "release-identity.sh", "build-release.sh", "package-dmg.sh", "verify-release.sh",
                     "scan_release_privacy.py", "build-only.sh", "macos-bundle.sh"):
            shutil.copy2(REPO / "scripts" / name, self.scripts / name)
        # The builder's pre-signing privacy gate reads this reviewed list. The
        # one entry names the fixture dashboard's property access (#129 shape).
        (self.scripts / "release-privacy-allowlist.json").write_text(json.dumps({
            "version": 1, "reviewer": "fixture-review", "reviewedAt": "2026-11-13",
            "comment": "Fixture allowlist for the builder's pre-signing privacy gate.",
            "entries": [{"path": "Contents/Resources/index.html", "rule": "forbidden_value",
                         "match": ALLOWLISTED_VALUE, "reason": "Fixture dashboard property access, not a path.",
                         "reviewer": "fixture-review", "reviewedAt": "2026-11-13"}]}))
        self.bin = self.root / "bin"
        self.bin.mkdir()
        stub = self.root / "stub.py"
        stub.write_text(STUB)
        for command in ("codesign", "lipo", "ditto", "xcrun", "spctl", "security", "git",
                        "xcodebuild", "swift", "xattr", "defaults", "plutil", "hdiutil"):
            path = self.bin / command
            path.write_text(f'#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(stub))} "$0" "$@"\n')
            path.chmod(0o755)
        self.log = self.root / "commands.jsonl"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("VISUALIZER_")}
        # Explicit portable guard stub in the isolated fixture module search path.
        # Production has no skip switch. Keep the builder's host guard stubbed too.
        (self.scripts / 'bounded_build.py').write_text(
            'import json, os\n'
            'class Refused(RuntimeError): pass\n'
            'def guard(path, reserve_gib=0):\n'
            '    with open(os.environ["STUB_LOG"], "a") as f:\n'
            '        f.write(json.dumps(["storage-guard", str(path), reserve_gib]) + "\\n")\n'
            '    if os.environ.get("STORAGE_REFUSE"): raise Refused("fixture storage refusal")\n'
            'if __name__ == "__main__": guard(os.getcwd())\n')
        host_guard = self.root / 'storage_guard.py'
        host_guard.write_text('import os, sys\nsys.exit(2 if os.environ.get("STORAGE_REFUSE") else 0)\n')
        self.env.update(PATH=f"{self.bin}:{os.environ['PATH']}", STUB_LOG=str(self.log),
                        FIXTURE_ROOT=str(self.root), TMPDIR=str(self.root), PYTHONDONTWRITEBYTECODE="1",
                        VISUALIZER_DISTRIBUTION_MODE="developer-id", VISUALIZER_TEAM_ID="ABCDE12345",
                        VISUALIZER_SIGN_IDENTITY=IDENTITY,
                        VISUALIZER_STORAGE_GUARD=str(host_guard))
        self.app = self.root / "input.app"
        for rel in ("Contents/MacOS/visualizer", "Contents/Resources/visualizer-api"):
            path = self.app / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fake executable: not launched")
            path.chmod(0o755)
        for name in ("LICENSE", "THIRD-PARTY-NOTICES.md"):
            (self.repo / name).write_text("fixture notice")
            (self.app / "Contents/Resources" / name).write_text("fixture notice")
        vendor = self.repo / "visualizer/visualizer/BlobWorldWeb/vendor"
        vendor.mkdir(parents=True)
        for name in ("phaser-LICENSE.md", "PressStart2P-OFL.txt"):
            (vendor / name).write_text("fixture notice")
        entitlements = self.repo / "visualizer/visualizer/visualizer.entitlements"
        entitlements.write_text('<?xml version="1.0"?><plist version="1.0"><dict/></plist>')
        (self.app / "Contents/Resources/index.html").write_text(
            "<script>const limit = rateLimits" + ALLOWLISTED_VALUE + ";</script>\n")
        (self.app / "Contents/Info.plist").write_text("fixture info")
        self.output = self.root / "new-output"
        self.dmg = self.root / 'packaged.dmg'
        self.dmg.write_bytes(b'already packaged fixture DMG')

    def dmg_tool(self, submit=False, output=None, **extra):
        args = ('--submit', '--keychain-profile', 'FAKE_PROFILE') if submit else ()
        return self.run_tool('notarize-dmg', self.dmg, '--output', output or self.output, *args, **extra)

    def test_dmg_no_submit_stages_unchanged_without_signing_or_credentials(self):
        before = self.dmg.read_bytes()
        self.assert_ok(self.dmg_tool())
        self.assertEqual(self.dmg.read_bytes(), before)
        self.assertEqual((self.output / self.dmg.name).read_bytes(), before)
        receipt = json.loads((self.output / 'notarization.json').read_text())
        self.assertEqual(receipt['status'], 'not submitted')
        self.assertFalse(any(c[0] in ('codesign', 'security', 'xcrun', 'spctl') for c in self.commands()))

    def test_dmg_success_signs_only_copy_with_timestamp_and_no_runtime(self):
        before = self.dmg.read_bytes()
        self.assert_ok(self.dmg_tool(submit=True, NO_RUNTIME='1'))
        self.assertEqual(self.dmg.read_bytes(), before)
        staged = str(self.output / self.dmg.name)
        signs = [c for c in self.commands() if '--sign' in c]
        self.assertEqual(signs, [['codesign', '--force', '--sign', IDENTITY, '--timestamp', staged]])
        checks = [c for c in self.commands() if c[0] == 'codesign' and '-R' in c]
        self.assertTrue(checks)
        for check in checks:
            self.assertTrue(check[check.index('-R') + 1].startswith('=anchor apple generic'))
        requirement = checks[0][checks[0].index('-R') + 1]
        for expected in ('anchor apple generic', '1.2.840.113635.100.6.1.13', IDENTITY, 'ABCDE12345'):
            self.assertIn(expected, requirement)
        self.assertIn(['xcrun', 'stapler', 'staple', staged], self.commands())
        self.assertIn(['xcrun', 'stapler', 'validate', staged], self.commands())
        self.assertIn(['spctl', '--assess', '--type', 'open', '--context', 'context:primary-signature', '--verbose=4', staged], self.commands())
        self.assertTrue(all('--arch' not in c and '--options' not in c for c in self.commands() if c[0] == 'codesign'))
        self.assertIn('Gatekeeper assessment passed', json.loads((self.output / 'notarization.json').read_text())['status'])
        self.assertTrue(any(c[:3] == ['xcrun', 'notarytool', 'info'] and REQUEST in c for c in self.commands()))

    def test_dmg_bad_signatures_stop_before_upload(self):
        for index, change in enumerate(({'ACTUAL_IDENTITY': 'Wrong Signer'}, {'ACTUAL_TEAM': 'ZZZZZ99999'},
                                        {'TRUST_FAIL': '1'}, {'NO_TIMESTAMP': '1'}, {'SIGN_FAIL': '1'})):
            with self.subTest(change=change):
                start = len(self.commands())
                result = self.dmg_tool(submit=True, output=self.root / f'bad-sign-{index}', **change)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(any(c[:2] == ['xcrun', 'notarytool'] for c in self.commands()[start:]))

    def test_dmg_notary_rejection_and_malformed_json_stop_before_staple(self):
        failures = ({'NOTARY_STATUS': 'Invalid'}, {'NOTARY_STATUS': 'accepted'}, {'MALFORMED_NOTARY': '1'},
                    {'NOTARY_JSON': '[]'}, {'NOTARY_JSON': 'null'}, {'NOTARY_JSON': '{}'},
                    {'NOTARY_JSON': '{"id":"not-a-uuid","status":"Accepted"}'},
                    {'INFO_JSON': '[]'}, {'INFO_JSON': 'not JSON'},
                    {'INFO_STATUS': 'In Progress'}, {'INFO_ID': '87654321-1234-1234-1234-123456789abc'})
        for index, change in enumerate(failures):
            with self.subTest(change=change):
                start = len(self.commands())
                result = self.dmg_tool(submit=True, output=self.root / f'bad-notary-{index}', **change)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('Traceback', result.stderr)
                self.assertFalse(any(c[:2] == ['xcrun', 'stapler'] for c in self.commands()[start:]))

    def test_dmg_stapler_and_gatekeeper_failures_never_claim_success(self):
        for index, flag in enumerate(('STAPLE_FAIL', 'VALIDATE_FAIL', 'ASSESS_FAIL')):
            with self.subTest(flag=flag):
                output = self.root / f'failed-final-{index}'
                result = self.dmg_tool(submit=True, output=output, **{flag: '1'})
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('Accepted and stapled', result.stdout)
                self.assertIn('unverified', json.loads((output / 'notarization.json').read_text())['status'])

    def test_dmg_requires_config_and_explicit_profile(self):
        self.assertNotEqual(self.dmg_tool(VISUALIZER_TEAM_ID='').returncode, 0)
        self.assertNotEqual(self.dmg_tool(VISUALIZER_SIGN_IDENTITY='-').returncode, 0)
        self.assertNotEqual(self.dmg_tool(VISUALIZER_DISTRIBUTION_MODE='local').returncode, 0)
        for args in (('--submit',), ('--keychain-profile', 'FAKE_PROFILE')):
            self.assertNotEqual(self.run_tool('notarize-dmg', self.dmg, '--output', self.output, *args).returncode, 0)
        self.assertFalse(self.output.exists())
        self.assertFalse(self.commands())

    def test_app_and_dmg_output_symlinks_installed_paths_and_existing_refused(self):
        self.output.mkdir()
        dangling = self.root / 'dangling'
        dangling.symlink_to(self.root / 'missing-target')
        alias = self.root / 'alias'
        alias.symlink_to(self.root / 'missing-parent', target_is_directory=True)
        outputs = (self.output, dangling, alias / 'new', self.repo / 'new',
                   self.app / 'new', self.root / 'applications/new',
                   self.root / 'APPLICATIONS', self.root / 'Bundle.APP/new',
                   self.root / '.TIC-TOOLS-BUILDS/new', self.root / '.bounded-output/new')
        for output in outputs:
            for command, source in (('notarize', self.app), ('notarize-dmg', self.dmg)):
                with self.subTest(command=command, output=str(output)):
                    self.assertNotEqual(self.run_tool(command, source, '--output', output).returncode, 0)
        self.assertFalse((self.root / 'missing-target').exists())
        self.assertFalse(self.commands())

    def test_app_and_dmg_storage_refusal_precedes_all_writes(self):
        for command, source, submit in (('notarize', self.app, False), ('notarize', self.app, True),
                                        ('notarize-dmg', self.dmg, False), ('notarize-dmg', self.dmg, True)):
            with self.subTest(command=command, submit=submit):
                start = len(self.commands())
                args = ('--submit', '--keychain-profile', 'FAKE_PROFILE') if submit else ()
                result = self.run_tool(command, source, '--output', self.output, *args, STORAGE_REFUSE='1')
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('storage refusal', result.stderr)
                self.assertFalse(self.output.exists())
                self.assertTrue(any(c[0] == 'storage-guard' for c in self.commands()[start:]))
                self.assertFalse(any(c[0] in ('ditto', 'xcrun', 'codesign') for c in self.commands()[start:]))

    def test_storage_reserve_targets_output_filesystem_and_counts_logical_bytes(self):
        # Sparse logical bytes reserve full copy capacity, not allocated disk blocks.
        large = self.app / 'Contents/Resources/sparse'
        with large.open('wb') as stream:
            stream.truncate(2**20)
        for index, (command, source, submit) in enumerate((('notarize', self.app, False),
                                                         ('notarize', self.app, True),
                                                         ('notarize-dmg', self.dmg, True))):
            output = self.root / 'absent-parent' / str(index)
            ancestor = output.parent
            while not ancestor.exists():
                ancestor = ancestor.parent
            args = ('--submit', '--keychain-profile', 'FAKE_PROFILE') if submit else ()
            start = len(self.commands())
            self.assert_ok(self.run_tool(command, source, '--output', output, *args))
            guards = [c for c in self.commands()[start:] if c[0] == 'storage-guard']
            self.assertEqual(len(guards), 1)
            self.assertEqual(guards[0][1], str(ancestor))
            size = sum(p.lstat().st_size for p in source.rglob('*')) + source.lstat().st_size if source.is_dir() else source.stat().st_size
            multiplier = 3 if command == 'notarize' and submit else 1
            self.assertGreaterEqual(guards[0][2] * 2**30, multiplier * size + 64 * 2**20)

    def run_tool(self, *args, **extra):
        return subprocess.run([sys.executable, str(self.scripts / "apple_distribution.py"), *map(str, args)],
                              env=dict(self.env, **extra), capture_output=True, text=True)

    def commands(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def assert_ok(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def snapshot(self):
        return {str(p.relative_to(self.app)): p.read_bytes() for p in self.app.rglob('*') if p.is_file()}

    def test_config_explicit_identity_and_team_required(self):
        self.assert_ok(self.run_tool("config"))
        for changes in ({"VISUALIZER_SIGN_IDENTITY": ""}, {"VISUALIZER_SIGN_IDENTITY": "-"},
                        {"VISUALIZER_SIGN_IDENTITY": "driptothebone Code Signing"},
                        {"VISUALIZER_TEAM_ID": ""}, {"VISUALIZER_TEAM_ID": "ZZZZZ99999"},
                        {"VISUALIZER_TEAM_ID": "ABCDE12345\n"}, {"VISUALIZER_DISTRIBUTION_MODE": "local"}):
            with self.subTest(changes=changes):
                self.assertNotEqual(self.run_tool("config", **changes).returncode, 0)
        self.assertEqual(self.commands(), [], "config must not probe Keychain")

    def test_secure_signing_args_and_missing_helper_fail_closed(self):
        harness = '. "$1"; visualizer_codesign_sign_args'
        def invoke(**extra):
            return subprocess.run(["bash", "-c", harness, "_", str(self.scripts / "release-identity.sh")],
                                  env=dict(self.env, **extra), capture_output=True, text=True)
        result = invoke()
        self.assert_ok(result)
        self.assertEqual(result.stdout.splitlines(), ['--sign', IDENTITY, '--timestamp', '--options', 'runtime'])
        self.assertNotEqual(invoke(VISUALIZER_SIGN_IDENTITY="-").returncode, 0)
        self.assertNotEqual(invoke(VISUALIZER_DISTRIBUTION_MODE="local").returncode, 0)
        self.assertNotEqual(invoke(VISUALIZER_DISTRIBUTION_MODE="typo").returncode, 0)
        (self.scripts / "apple_distribution.py").rename(self.root / "missing-helper.py")
        self.assertNotEqual(invoke().returncode, 0)
        self.assert_ok(invoke(VISUALIZER_DISTRIBUTION_MODE="local", VISUALIZER_SIGN_IDENTITY="-"))

    def test_verifier_success_and_load_bearing_rejections(self):
        self.assert_ok(self.run_tool("verify", self.app))
        for change in ({"ACTUAL_IDENTITY": "Wrong Signer"}, {"ACTUAL_TEAM": "ZZZZZ99999"},
                       {"TRUST_FAIL": "1"}, {"BAD_CLI": "1"}, {"NO_RUNTIME": "1"},
                       {"NO_TIMESTAMP": "1"}, {"BAD_ENTITLEMENTS": "1"}, {"THIN": "1"}):
            with self.subTest(change=change):
                self.assertNotEqual(self.run_tool("verify", self.app, **change).returncode, 0)
        checks = [c for c in self.commands() if c[0] == "codesign" and "-R" in c]
        self.assertTrue(checks)
        for check in checks:
            self.assertTrue(check[check.index('-R') + 1].startswith('=anchor apple generic'))
        self.assertIn("1.2.840.113635.100.6.1.13", checks[0][checks[0].index('-R') + 1])
        self.assertTrue(any('--arch' in c and 'x86_64' in c and c[-1].endswith('visualizer-api') for c in self.commands()))

    def test_missing_cli_rejected(self):
        (self.app / "Contents/Resources/visualizer-api").rename(self.root / "removed-cli")
        self.assertNotEqual(self.run_tool("verify", self.app).returncode, 0)

    def test_no_submission_by_default_and_input_unchanged(self):
        before = self.snapshot()
        result = self.run_tool("notarize", self.app, "--output", self.output)
        self.assert_ok(result)
        self.assertIn("NOT SUBMITTED", result.stdout)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(json.loads((self.output / "notarization.json").read_text())["status"], "not submitted")
        self.assertFalse(any(c[0] in ("security", "xcrun", "spctl") for c in self.commands()))
        self.assertFalse(any('--force' in c for c in self.commands()))

    def test_existing_and_unsafe_outputs_refused(self):
        self.output.mkdir()
        for output in (self.output, self.app / 'nested', self.repo / 'new', Path('/Applications/new-notary')):
            self.assertNotEqual(self.run_tool("notarize", self.app, "--output", output).returncode, 0)
        self.assertFalse(self.commands())

    def test_submit_requires_explicit_existing_profile_selection(self):
        self.assertNotEqual(self.run_tool("notarize", self.app, "--output", self.output, "--submit").returncode, 0)
        self.assertNotEqual(self.run_tool("notarize", self.app, "--output", self.output,
                                         "--keychain-profile", "FAKE_PROFILE").returncode, 0)
        self.assertFalse(self.output.exists())

    def submit(self, **extra):
        return self.run_tool("notarize", self.app, "--output", self.output,
                             "--submit", "--keychain-profile", "FAKE_PROFILE", **extra)

    def test_explicit_accepted_notary_staples_only_new_copy(self):
        before = self.snapshot()
        self.assert_ok(self.submit())
        self.assertEqual(self.snapshot(), before)
        receipt = json.loads((self.output / 'notarization.json').read_text())
        self.assertEqual(receipt['submission']['id'], REQUEST)
        self.assertIn('staple validated', receipt['status'])
        staples = [c for c in self.commands() if c[:3] == ['xcrun', 'stapler', 'staple']]
        self.assertEqual(staples, [['xcrun', 'stapler', 'staple', str(self.output / 'visualizer.app')]])
        self.assertTrue(any(c[:3] == ['xcrun', 'notarytool', 'info'] and REQUEST in c for c in self.commands()))

    def test_invalid_notary_never_staples(self):
        self.assertNotEqual(self.submit(NOTARY_STATUS='Invalid').returncode, 0)
        self.assertFalse(any(c[:2] == ['xcrun', 'stapler'] for c in self.commands()))

    def test_unconfirmed_notary_never_staples(self):
        self.assertNotEqual(self.submit(INFO_STATUS='In Progress').returncode, 0)
        self.assertFalse(any(c[:2] == ['xcrun', 'stapler'] for c in self.commands()))

    def test_wrong_request_id_never_staples(self):
        self.assertNotEqual(self.submit(INFO_ID='87654321-1234-1234-1234-123456789abc').returncode, 0)
        self.assertFalse(any(c[:2] == ['xcrun', 'stapler'] for c in self.commands()))

    def test_malformed_notary_never_staples(self):
        self.assertNotEqual(self.submit(MALFORMED_NOTARY='1').returncode, 0)
        self.assertFalse(any(c[:2] == ['xcrun', 'stapler'] for c in self.commands()))

    def test_staple_failure_is_not_success(self):
        result = self.submit(STAPLE_FAIL='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('Accepted and stapled', result.stdout)
        self.assertIn('unverified', json.loads((self.output / 'notarization.json').read_text())['status'])

    def test_staple_validation_failure_is_not_success(self):
        self.assertNotEqual(self.submit(VALIDATE_FAIL='1').returncode, 0)

    def test_gatekeeper_failure_is_not_success(self):
        self.assertNotEqual(self.submit(ASSESS_FAIL='1').returncode, 0)

    def build(self, **extra):
        return subprocess.run(['bash', str(self.scripts / 'build-release.sh'), '--output', str(self.output),
                               '--candidate-id', 'fake-candidate'], env=dict(self.env, **extra),
                              capture_output=True, text=True)

    def bounded_build(self, **extra):
        return subprocess.run(['bash', str(self.scripts / 'build-only.sh')],
                              env=dict(self.env, **extra), capture_output=True, text=True)

    def test_both_builders_prepare_universal_binaries_before_signing(self):
        before = self.snapshot()
        for build in (self.bounded_build, self.build):
            with self.subTest(build=build.__name__):
                start = len(self.commands())
                self.assert_ok(build())
                commands = self.commands()[start:]
                xcode = next(c for c in commands if c[0] == 'xcodebuild' and 'build' in c)
                self.assertIn('ARCHS=arm64 x86_64', xcode)
                self.assertIn('ONLY_ACTIVE_ARCH=NO', xcode)
                swift = [c for c in commands if c[:2] == ['swift', 'build']]
                self.assertEqual(len(swift), 2)
                self.assertIn('--product', swift[0])
                self.assertIn('--show-bin-path', swift[1])
                for command in swift:
                    self.assertEqual([command[i + 1] for i, a in enumerate(command) if a == '--arch'],
                                     ['arm64', 'x86_64'])
                self.assertEqual(swift[0][swift[0].index('--scratch-path') + 1],
                                 swift[1][swift[1].index('--scratch-path') + 1])
                signing = next(i for i, c in enumerate(commands) if c[:2] == ['codesign', '--force'])
                checks = [Path(c[-1]).name for c in commands[:signing] if c[:2] == ['lipo', '-archs']]
                self.assertCountEqual(checks, ['visualizer', 'visualizer-api'])
                if build == self.bounded_build:
                    signs = [c for c in commands if c[:2] == ['codesign', '--force']]
                    self.assertEqual(len(signs), 2)
                    for command in signs:
                        self.assertEqual(command[command.index('--sign') + 1], '-')
                    self.assertFalse(any(c[0] == 'security' for c in commands))
                    self.assertTrue((self.repo / '.bounded-cache/build-privacy-scan.txt').is_file())
        self.assertEqual(self.snapshot(), before)

    def test_thin_cli_stops_both_builders_before_signing(self):
        for build in (self.bounded_build, self.build):
            result = build(THIN_EXECUTABLE='visualizer-api')
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('expected arm64 and x86_64', result.stderr)
            self.assertFalse(any(c[0] == 'codesign' for c in self.commands()))

    def test_thin_app_stops_both_builders_before_signing(self):
        for build in (self.bounded_build, self.build):
            result = build(THIN_EXECUTABLE='visualizer')
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('expected arm64 and x86_64', result.stderr)
            self.assertFalse(any(c[0] == 'codesign' for c in self.commands()))

    def test_strip_failure_stops_both_builders_before_signing(self):
        for build in (self.bounded_build, self.build):
            self.assertNotEqual(build(STRIP_FAIL='1').returncode, 0)
            self.assertFalse(any(c[0] == 'codesign' for c in self.commands()))

    def test_oversize_member_stops_both_builders_before_signing(self):
        for build in (self.bounded_build, self.build):
            self.assert_privacy_gate_stopped_before_signing(build(OVERSIZE='1'), 'oversize_file')

    def test_uninspectable_link_stops_both_builders_before_signing(self):
        (self.app / 'Contents/Resources/link').symlink_to('unavailable')
        for build in (self.bounded_build, self.build):
            self.assert_privacy_gate_stopped_before_signing(build(), 'symlink')

    def test_bundle_cannot_hide_files_in_source_scan_exclusions(self):
        resources = self.app / 'Contents/Resources'
        (resources / 'unreviewed.o').write_bytes(b'fixture')
        (resources / '.build').mkdir()
        for build in (self.bounded_build, self.build):
            self.assert_privacy_gate_stopped_before_signing(build(), 'excluded_file', 'excluded_directory')

    def test_local_publisher_builder_handles_empty_valid_only_on_system_bash(self):
        before = self.snapshot()
        result = self.build(VISUALIZER_DISTRIBUTION_MODE='local',
                            VISUALIZER_SIGN_IDENTITY='Fixture Local Publisher')
        self.assert_ok(result)
        identities = [c for c in self.commands() if c[:2] == ['security', 'find-identity']]
        self.assertEqual(len(identities), 1)
        self.assertNotIn('-v', identities[0])
        signs = [c for c in self.commands() if '--force' in c]
        self.assertGreaterEqual(len(signs), 2)
        for command in signs:
            self.assertIn('--timestamp=none', command)
            self.assertNotIn('--options', command)
        self.assertEqual(self.snapshot(), before)

    def test_missing_local_publisher_stops_before_compile_without_fallback(self):
        result = self.build(VISUALIZER_DISTRIBUTION_MODE='local',
                            VISUALIZER_SIGN_IDENTITY='Fixture Local Publisher',
                            MISSING_IDENTITY='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('No signing fallback is performed', result.stderr)
        self.assertFalse(any(c[0] == 'xcodebuild' for c in self.commands()))
        self.assertFalse((self.output / 'fake-candidate').exists())

    def test_builder_signs_app_and_cli_securely(self):
        before = self.snapshot()
        self.assert_ok(self.build())
        signs = [c for c in self.commands() if '--force' in c]
        self.assertEqual(len(signs), 2)
        for command in signs:
            self.assertIn('--timestamp', command)
            self.assertIn('runtime', command)
            self.assertNotIn('--timestamp=none', command)
        self.assertTrue(any(c[-1].endswith('visualizer-api') for c in signs))
        self.assertEqual(self.snapshot(), before)
        self.assertTrue(any(c[:2] == ['security', 'find-identity'] and '-v' in c for c in self.commands()))

    def assert_privacy_gate_stopped_before_signing(self, result, *expected):
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('not signing', result.stderr)
        for text in expected:
            self.assertIn(text, result.stderr)
        self.assertFalse([c for c in self.commands() if c[0] == 'codesign'])
        self.assertFalse((self.output / 'fake-candidate/build-identity.txt').exists())

    def test_builder_privacy_gate_passes_reviewed_bundle_before_signing(self):
        self.assert_ok(self.build())
        report = (self.output / 'fake-candidate/build-privacy-scan.txt').read_text()
        self.assertNotIn('stale_allowlist_entry', report)
        self.assertTrue([c for c in self.commands() if c[0] == 'codesign' and '--force' in c])

    def test_builder_stale_allowlist_entry_stops_before_signing(self):
        # Issue #129: the dashboard stopped using the allowlisted property, so
        # the reviewed entry matches nothing. The build must refuse, not sign.
        (self.app / "Contents/Resources/index.html").write_text("<script>const limit = 1;</script>\n")
        self.assert_privacy_gate_stopped_before_signing(self.build(), 'stale_allowlist_entry', 'entry_0')

    def test_builder_unreviewed_privacy_hit_stops_before_signing(self):
        (self.app / "Contents/Resources/notes.txt").write_text("built in " + UNREVIEWED_PATH + "\n")
        self.assert_privacy_gate_stopped_before_signing(self.bounded_build())
        self.assert_privacy_gate_stopped_before_signing(self.build())

    def test_builder_missing_privacy_allowlist_fails_closed(self):
        (self.scripts / "release-privacy-allowlist.json").unlink()
        self.assert_privacy_gate_stopped_before_signing(self.build(), 'release-privacy-allowlist.json is missing')

    def test_builder_sign_failure_stops_before_identity_receipt(self):
        self.assertNotEqual(self.build(SIGN_FAIL='1').returncode, 0)
        self.assertFalse((self.output / 'fake-candidate/build-identity.txt').exists())
        self.assertEqual(len([c for c in self.commands() if '--force' in c]), 1)

    def test_builder_missing_or_wrong_identity_stops_before_build(self):
        self.assertNotEqual(self.build(MISSING_IDENTITY='1').returncode, 0)
        self.assertFalse(any(c[0] == 'xcodebuild' for c in self.commands()))

    def test_builder_wrong_actual_team_stops_before_identity_receipt(self):
        self.assertNotEqual(self.build(ACTUAL_TEAM='ZZZZZ99999').returncode, 0)
        self.assertFalse((self.output / 'fake-candidate/build-identity.txt').exists())

    def test_package_developer_id_label_and_staged_verification(self):
        result = subprocess.run(['bash', str(self.scripts / 'package-dmg.sh'), str(self.app), str(self.output)],
                                env=dict(self.env, VALIDATE_FAIL='1'), capture_output=True, text=True)
        self.assert_ok(result)
        install = (self.output / 'Visualizer-1.5.38-macOS-universal.dmg.fixture/INSTALL.txt').read_text()
        self.assertNotIn('Fixture Publisher', install)
        self.assertIn('This app is signed with an Apple Developer ID (team ABCDE12345).', install)
        self.assertIn('Notarization has NOT been established', install)
        self.assertNotIn('not a Developer ID build', install)
        self.assertNotIn('self-signed identity', install)
        verified = [c[-1] for c in self.commands() if c[0] == 'codesign' and '-R' in c]
        self.assertTrue(any('visualizer-dmg-stage.' in p for p in verified))
        self.assertTrue(any('visualizer-dmg-verify.' in p for p in verified))

    def test_package_self_signed_labels_omit_signer_names(self):
        cases = (
            ('driptothebone Code Signing', 'This app is SIGNED BY ITS PUBLISHER', 'ITS PUBLISHER, driptothebone'),
            ('Fixture Publisher Code Signing', 'This app is signed with a self-signed certificate', 'Fixture Publisher'),
        )
        for index, (identity, description, name) in enumerate(cases):
            with self.subTest(identity=identity):
                output = self.output / str(index)
                result = subprocess.run(['bash', str(self.scripts / 'package-dmg.sh'), str(self.app), str(output)],
                                        env=dict(self.env, VISUALIZER_DISTRIBUTION_MODE='local',
                                                 VISUALIZER_SIGN_IDENTITY=identity), capture_output=True, text=True)
                self.assert_ok(result)
                install = (output / 'Visualizer-1.5.38-macOS-universal.dmg.fixture/INSTALL.txt').read_text()
                self.assertNotIn(name, install)
                self.assertIn(description, install)
                self.assertIn('NOT NOTARIZED.', install)

    def test_new_files_are_export_allowlisted(self):
        allowlist = (REPO / 'scripts/release-allowlist.txt').read_text().splitlines()
        self.assertIn('scripts/apple_distribution.py', allowlist)
        self.assertIn('scripts/tests/test_apple_distribution.py', allowlist)

    def test_verifier_executes_developer_id_and_required_notarization_gates(self):
        # Exercise the exact production signature/Gatekeeper sections with only
        # unrelated asset/privacy/UI gates omitted. No app executable is run.
        text = (self.scripts / 'verify-release.sh').read_text()
        signature_start = '# -------------------------------------------------------------- signature ---'
        signature_end = '# Entitlements are fail-closed:'
        gatekeeper_start = '# ------------------------------------------------------------- Gatekeeper ---'
        gatekeeper_end = '# -------------------------------------------- dynamic-library inventory ---'
        for marker in (signature_start, signature_end, gatekeeper_start, gatekeeper_end):
            self.assertEqual(text.count(marker), 1)
        body = text.split(signature_start)[1].split(signature_end)[0]
        body += text.split(gatekeeper_start)[1].split(gatekeeper_end)[0]
        harness = ('set -uo pipefail\n. "$1"\nAPP="$2"\nREPORT="$3"\n'
                   'REQUIRE_NOTARIZED=1\nFAILED=0\n'
                   'pass() { printf "PASS %s\\n" "$1"; }\n'
                   'fail() { printf "FAIL %s\\n" "$1"; FAILED=1; }\n'
                   + body + '\nexit "$FAILED"\n')
        def check(**extra):
            return subprocess.run(['bash', '-c', harness, '_', str(self.scripts / 'release-identity.sh'),
                                   str(self.app), str(self.root / 'verification.txt')],
                                  env=dict(self.env, **extra), capture_output=True, text=True)
        self.assert_ok(check())
        for changes in ({'ACTUAL_TEAM': 'ZZZZZ99999'}, {'BAD_CLI': '1'},
                        {'VALIDATE_FAIL': '1'}, {'ASSESS_FAIL': '1'}):
            with self.subTest(changes=changes):
                self.assertNotEqual(check(**changes).returncode, 0)

    def test_builder_preserves_shared_cache_and_refuses_existing_candidate(self):
        self.output.mkdir()
        for name in ('.deriveddata', '.cli-build'):
            cache = self.output / name
            cache.mkdir()
            (cache / 'protected').write_bytes(b'current managed bytes')
        self.assert_ok(self.build())
        for name in ('.deriveddata', '.cli-build'):
            self.assertEqual((self.output / name / 'protected').read_bytes(), b'current managed bytes')
        before = self.commands()
        self.assertNotEqual(self.build().returncode, 0)
        self.assertFalse(any(c[0] in ('codesign', 'xcodebuild', 'swift') for c in self.commands()[len(before):]))

    def test_package_wrong_team_never_creates_dmg(self):
        result = subprocess.run(['bash', str(self.scripts / 'package-dmg.sh'), str(self.app), str(self.output)],
                                env=dict(self.env, ACTUAL_TEAM='ZZZZZ99999'), capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(c[:2] == ['hdiutil', 'create'] for c in self.commands()))

    def test_package_valid_ticket_label_does_not_claim_dmg_notarization(self):
        result = subprocess.run(['bash', str(self.scripts / 'package-dmg.sh'), str(self.app), str(self.output)],
                                env=self.env, capture_output=True, text=True)
        self.assert_ok(result)
        install = (self.output / 'Visualizer-1.5.38-macOS-universal.dmg.fixture/INSTALL.txt').read_text()
        self.assertIn('notarization ticket was validated for this app', install)
        self.assertIn('does not notarize the DMG container', install)


if __name__ == '__main__':
    unittest.main()
