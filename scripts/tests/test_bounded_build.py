"""Real sandbox Git/build subprocess tests; never builds/installs a product."""
import ast
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
SPEC = importlib.util.spec_from_file_location('bounded', Path(__file__).resolve().parents[1] / 'bounded_build.py')
assert SPEC and SPEC.loader
m = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(m)


SPOTLIGHT_EXCLUDED_SUFFIX = '.noindex'


def fixture_folder():
    """A private temporary folder that macOS Spotlight never indexes.

    The real-lsof cases close their own handle and then expect lsof to find
    no holder. On macOS, Spotlight (`mdworker_`) opens fresh files in the
    temporary folder to index them, so an artifact built in a plain temp
    folder can be held by mdworker at that instant and `Manager.idle`
    correctly refuses it. Spotlight skips every folder whose name ends in
    `.noindex` and everything below it, so no outside indexer opens these
    files. bounded_build's refusal itself stays unchanged.
    """
    return tempfile.TemporaryDirectory(prefix='bounded-build-', suffix=SPOTLIGHT_EXCLUDED_SUFFIX)


_LSOF_WARNING = []


def real_lsof_warning():
    """The first warning this host's real lsof prints for a quiet private file.

    `Manager.idle` refuses any lsof stderr ("lsof inspection failed"): output
    lsof itself calls incomplete is never proof that an artifact is unused.
    Some hosts warn on every query (a non-root user on a Linux machine gets
    `can't stat() tracefs/overlay/nsfs file system ...` for kernel and
    container mounts it may not stat), so there the real-lsof cleanup cases
    can only ever be refused.
    """
    if not _LSOF_WARNING:
        warning = None
        if shutil.which('lsof'):
            with fixture_folder() as folder:
                quiet = Path(folder) / 'closed'
                quiet.write_text('')  # closed again: no process has it open
                found = subprocess.run(['lsof', '-nP', '--', str(quiet)], capture_output=True, text=True)
            if found.returncode == 1 and not found.stdout and found.stderr.strip():
                warning = found.stderr.strip().splitlines()[0]
        _LSOF_WARNING.append(warning)
    return _LSOF_WARNING[0]


class BoundedBuildTests(unittest.TestCase):
    def real_lsof(self):
        """Cases that retire an artifact through the REAL lsof call this first."""
        warning = real_lsof_warning()
        if warning:
            self.skipTest("this host's lsof warns on every query (" + warning + "), and bounded_build refuses "
                          "incomplete lsof output by design (test_retire_current_missing_or_failed_inspection_is_fail_closed "
                          "covers that refusal), so a real-lsof retirement cannot succeed here")

    def setUp(self):
        self.tmp = fixture_folder()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve()
        self.repo = self.base / 'repo'
        self.repo.mkdir()
        self.git('init', '-q')
        self.git('config', 'user.name', 'Build Fixture')
        self.git('config', 'user.email', 'visualizer-build-test@example.invalid')
        (self.repo / '.gitignore').write_text('out/\n')
        (self.repo / 'source').write_text('version one')
        (self.repo / 'builder.py').write_text(
            "from pathlib import Path\np=Path('out'); p.mkdir(exist_ok=True)\n"
            "counter=p/'count'; counter.write_text(str(int(counter.read_text())+1) if counter.exists() else '1')\n"
            "(p/'artifact').write_text(Path('source').read_text())\n")
        self.git('add', '.')
        self.git('commit', '-qm', 'sandbox build fixture')
        self.config = {'name': 'sandbox', 'command': [sys.executable, 'builder.py'],
                       'verify': [[sys.executable, '-c', 'from pathlib import Path; import sys; assert Path(sys.argv[1]).read_text()', '{artifact}']],
                       'toolchain': [[sys.executable, '--version']], 'output': 'out/artifact', 'reserve_gib': 0}
        self.manager = m.Manager(self.repo, self.config, self.base / 'registry')
        self.guard = patch.object(m, 'guard', return_value=40)
        self.guard.start(); self.addCleanup(self.guard.stop)

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args], stderr=subprocess.STDOUT, text=True)

    @contextlib.contextmanager
    def locked(self):
        with self.manager.locked() as manager:
            yield manager

    @contextlib.contextmanager
    def retirement_inspection(self, active=None, process=None):
        """Inject OS inspection only; builds/verifiers remain real subprocesses."""
        original_run = subprocess.run
        original_output = subprocess.check_output
        def inspect(argv, **kwargs):
            if argv[0] == 'lsof':
                busy = active is not None and str(active) == argv[-1]
                return subprocess.CompletedProcess(argv, 0 if busy else 1,
                                                   'open artifact' if busy else '', '')
            return original_run(argv, **kwargs)
        def commands(argv, **kwargs):
            if argv == ['ps', '-axo', 'command']:
                return str(process) if process is not None else ''
            return original_output(argv, **kwargs)
        with patch.object(shutil, 'which', return_value='/fixture/lsof'), \
                patch.object(subprocess, 'run', side_effect=inspect), \
                patch.object(subprocess, 'check_output', side_effect=commands):
            yield

    def retirement_fixture(self, b, directory=False):
        if directory:
            b.config['command'] = [sys.executable, '-c',
                "from pathlib import Path; p=Path('out/artifact'); p.mkdir(parents=True); "
                "(p/'payload').write_text(Path('source').read_text())"]
            b.config['verify'] = [[sys.executable, '-c',
                "from pathlib import Path; import sys; assert (Path(sys.argv[1])/'payload').read_text()",
                '{artifact}']]
        built = b.build()
        with self.retirement_inspection():
            b.promote(built['fingerprint'])
        replacement = self.base / 'release' / 'artifact'
        replacement.parent.mkdir()
        if directory:
            replacement.mkdir()
            (replacement / 'payload').write_text('verified replacement')
        else:
            replacement.write_text('verified replacement')
        return built['fingerprint'], replacement, m.inventory(replacement)

    def test_retire_current_preserves_replacement_and_uses_approved_cleanup(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            old = Path(b.state['current']['path'])
            # An installed replacement may be open and referenced by a process.
            with self.retirement_inspection(active=replacement, process=replacement):
                result = b.retire_current(fingerprint, replacement, sha256)
                self.assertEqual(result['result'], 'RETIRED_CURRENT_NOT_DELETED')
                self.assertEqual(result['replacement'], {'path': str(replacement), 'sha256': sha256})
                self.assertNotIn('current', b.state)
                self.assertNotIn('candidate', b.state)
                self.assertFalse(old.exists())
                retired = Path(b.state['superseded']['path'])
                self.assertEqual(retired.read_text(), 'version one')
                self.assertEqual(m.inventory(replacement), sha256)
                with self.assertRaisesRegex(m.Refused, 'close out'):
                    b.build()
                plan = b.plan()
                self.assertEqual(plan['items'], [{'role': 'superseded', 'path': str(retired),
                                                 'sha256': m.inventory(retired)}])
                with self.assertRaises(m.Refused):
                    b.clean('wrong approval')
                b.clean(plan['approval_sha256'])
                self.assertFalse(retired.exists())
                self.assertEqual(m.inventory(replacement), sha256)
                self.assertEqual(b.build()['result'], 'BUILT')

    def assert_retirement_refused(self, b, fingerprint, replacement, sha256):
        before = m.inventory(b.store)
        state = json.loads(json.dumps(b.state))
        with self.assertRaises(m.Refused) as refusal:
            b.retire_current(fingerprint, replacement, sha256)
        self.assertEqual(b.state, state)
        self.assertEqual(m.inventory(b.store), before)
        return str(refusal.exception)

    def test_retire_current_requires_lock_exact_identity_and_owner(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            with self.retirement_inspection():
                self.assert_retirement_refused(b, 'wrong fingerprint', replacement, sha256)
                current = b.state['current']
                owner = current['repo']
                current['repo'] = str(self.base / 'other-repo')
                b.save()
                self.assert_retirement_refused(b, fingerprint, replacement, sha256)
                current['repo'] = owner
                b.save()
        with self.retirement_inspection():
            self.assert_retirement_refused(b, fingerprint, replacement, sha256)

    def test_retire_current_refuses_ambiguous_slots_and_unknown_slot_contents(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            with self.retirement_inspection():
                for role in ('candidate', 'pending', 'failed', 'superseded'):
                    with self.subTest(role=role):
                        b.state[role] = dict(b.state['current'])
                        b.save()
                        self.assert_retirement_refused(b, fingerprint, replacement, sha256)
                        b.state.pop(role)
                        b.save()
                extra = b.store / 'current' / 'unknown'
                extra.write_text('preserve unknown')
                self.assert_retirement_refused(b, fingerprint, replacement, sha256)
                extra.unlink()
                prior = b.store / 'superseded'
                prior.mkdir()
                self.assert_retirement_refused(b, fingerprint, replacement, sha256)
                prior.rmdir()

    def test_retire_current_requires_safe_external_matching_replacement(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            cases = [(replacement, '0' * 64), (replacement, sha256.upper()),
                     (replacement.parent / 'missing' / 'artifact', sha256),
                     (Path('release/artifact'), sha256),
                     (Path(b.state['current']['path']), b.state['current']['sha256']),
                     (b.store, m.inventory(b.store)),
                     (self.repo, m.inventory(self.repo))]
            wrong_name = replacement.parent / 'wrong-name'
            wrong_name.write_text('replacement')
            cases.append((wrong_name, m.inventory(wrong_name)))
            wrong_type = self.base / 'directory' / 'artifact'
            wrong_type.mkdir(parents=True)
            cases.append((wrong_type, m.inventory(wrong_type)))
            source = self.repo / 'artifact'
            source.write_text('source')
            self.git('add', 'artifact')
            cases.append((source, m.inventory(source)))
            other_repo = self.base / 'other-source'
            other_repo.mkdir()
            subprocess.check_call(['git', '-C', str(other_repo), 'init', '-q'])
            other_source = other_repo / 'artifact'
            other_source.write_text('source from another checkout')
            cases.append((other_source, m.inventory(other_source)))
            with self.retirement_inspection():
                for path, expected in cases:
                    with self.subTest(path=path, expected=expected):
                        self.assert_retirement_refused(b, fingerprint, path, expected)

    def test_retire_current_refuses_linked_and_special_replacements(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            linked = self.base / 'linked' / 'artifact'
            linked.parent.mkdir()
            linked.symlink_to(replacement)
            ancestor = self.base / 'ancestor'
            ancestor.symlink_to(replacement.parent, target_is_directory=True)
            hard = self.base / 'hard' / 'artifact'
            hard.parent.mkdir()
            os.link(replacement, hard)
            fifo = self.base / 'special' / 'artifact'
            fifo.parent.mkdir()
            os.mkfifo(fifo)
            with self.retirement_inspection():
                for path in (linked, ancestor / 'artifact', hard, fifo):
                    with self.subTest(path=path):
                        self.assert_retirement_refused(b, fingerprint, path, sha256)

    def test_retire_current_refuses_active_or_changed_current(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            current = Path(b.state['current']['path'])
            for inspection in ({'active': current}, {'process': current}):
                with self.subTest(inspection=inspection), self.retirement_inspection(**inspection):
                    self.assert_retirement_refused(b, fingerprint, replacement, sha256)
            current.write_text('changed current')
            with self.retirement_inspection():
                self.assert_retirement_refused(b, fingerprint, replacement, sha256)

    def test_retire_current_rechecks_replacement_after_verifier(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            state_bytes = (b.store / 'state.json').read_bytes()
            b.config['verify'] = [[sys.executable, '-c',
                "from pathlib import Path; import sys; Path(sys.argv[1]).write_text('verifier mutation')",
                '{artifact}']]
            with self.retirement_inspection(), self.assertRaises(m.Refused):
                b.retire_current(fingerprint, replacement, sha256)
            self.assertEqual((b.store / 'state.json').read_bytes(), state_bytes)
            self.assertTrue(Path(b.state['current']['path']).exists())
            self.assertFalse((b.store / 'superseded').exists())

    def test_retire_current_directory_artifacts_preserve_readonly_replacement(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b, directory=True)
            with self.retirement_inspection(active=replacement, process=replacement):
                result = b.retire_current(fingerprint, replacement, sha256)
                self.assertEqual((Path(result['path']) / 'payload').read_text(), 'version one')
                self.assertEqual(m.inventory(replacement), sha256)
                self.assertEqual(len(b.plan()['items']), 1)

    def test_retire_current_directory_overlap_and_unsafe_trees_are_refused(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b, directory=True)
            current = Path(b.state['current']['path'])
            descendant = current / 'artifact'
            descendant.mkdir()
            (descendant / 'payload').write_text('nested current')
            # Record the synthetic changed tree, so overlap, not hash mismatch, blocks it.
            b.state['current']['sha256'] = m.inventory(current)
            b.save()
            with self.retirement_inspection():
                self.assert_retirement_refused(b, fingerprint, descendant, m.inventory(descendant))
                nested_source = replacement / 'nested-source'
                nested_source.mkdir()
                subprocess.check_call(['git', '-C', str(nested_source), 'init', '-q'])
                self.assert_retirement_refused(b, fingerprint, replacement, m.inventory(replacement))
                shutil.rmtree(nested_source)
                for kind in ('symlink', 'hardlink', 'fifo'):
                    unsafe = replacement / 'unsafe'
                    if kind == 'symlink':
                        unsafe.symlink_to(self.repo / 'source')
                    elif kind == 'hardlink':
                        os.link(self.repo / 'source', unsafe)
                    else:
                        os.mkfifo(unsafe)
                    with self.subTest(kind=kind):
                        self.assert_retirement_refused(b, fingerprint, replacement, sha256)
                    unsafe.unlink()

    def test_retire_current_verifier_failure_and_save_failure_preserve_registry(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            before = m.inventory(b.store)
            state = json.loads(json.dumps(b.state))
            verify = b.config['verify']
            b.config['verify'] = [[sys.executable, '-c', 'raise SystemExit(9)']]
            with self.retirement_inspection(), self.assertRaises(subprocess.CalledProcessError):
                b.retire_current(fingerprint, replacement, sha256)
            self.assertEqual(m.inventory(b.store), before)
            b.config['verify'] = verify
            with self.retirement_inspection(), patch.object(b, 'save', side_effect=OSError('save failed')):
                with self.assertRaisesRegex(OSError, 'save failed'):
                    b.retire_current(fingerprint, replacement, sha256)
            self.assertEqual(b.state, state)
            self.assertEqual(m.inventory(b.store), before)
            self.assertEqual(m.inventory(replacement), sha256)

    def test_retire_current_cli_requires_explicit_options_and_returns_evidence(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
        config_path = self.base / 'config.json'
        config_path.write_text(json.dumps(self.config))
        argv = ['bounded_build.py', 'retire-current', '--repo', str(self.repo),
                '--config', str(config_path), '--store', str(b.store)]
        before = m.inventory(b.store)
        # Exercise argparse/main and a new Manager, using sandbox-only OS inspection.
        for options in ([], ['--fingerprint', fingerprint],
                        ['--fingerprint', fingerprint, '--replacement', str(replacement)]):
            with self.subTest(options=options), patch.object(sys, 'argv', argv + options), \
                    contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit):
                    m.main()
            self.assertEqual(m.inventory(b.store), before)
        output = io.StringIO()
        with self.retirement_inspection(), patch.object(sys, 'argv', argv + [
                '--fingerprint', fingerprint, '--replacement', str(replacement),
                '--replacement-sha256', sha256]), contextlib.redirect_stdout(output):
            m.main()
        result = json.loads(output.getvalue())
        self.assertEqual(result['result'], 'RETIRED_CURRENT_NOT_DELETED')
        self.assertEqual(result['replacement'], {'path': str(replacement), 'sha256': sha256})
        with self.locked() as b:
            self.assertNotIn('current', b.state)
            self.assertEqual(Path(b.state['superseded']['path']).read_text(), 'version one')

    def test_retire_current_missing_current_or_registry_is_not_created(self):
        with self.locked() as b:
            with self.retirement_inspection():
                self.assert_retirement_refused(b, 'missing', self.base / 'artifact', '0' * 64)
        config_path = self.base / 'config.json'
        config_path.write_text(json.dumps(self.config))
        unknown = self.base / 'unknown-registry'
        argv = ['bounded_build.py', 'retire-current', '--repo', str(self.repo),
                '--config', str(config_path), '--store', str(unknown), '--fingerprint', 'missing',
                '--replacement', str(self.base / 'artifact'), '--replacement-sha256', '0' * 64]
        with patch.object(sys, 'argv', argv), self.assertRaises(m.Refused):
            m.main()
        self.assertFalse(unknown.exists())

    def test_retire_current_rechecks_current_after_verifier(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            current = Path(b.state['current']['path'])
            state_bytes = (b.store / 'state.json').read_bytes()
            b.config['verify'] = [[sys.executable, '-c',
                "from pathlib import Path; import sys; Path(sys.argv[1]).write_text('changed current')",
                str(current)]]
            with self.retirement_inspection(), self.assertRaises(m.Refused):
                b.retire_current(fingerprint, replacement, sha256)
            self.assertEqual((b.store / 'state.json').read_bytes(), state_bytes)
            self.assertTrue(current.exists())
            self.assertFalse((b.store / 'superseded').exists())
            self.assertEqual(m.inventory(replacement), sha256)

    def test_retire_current_missing_or_failed_inspection_is_fail_closed(self):
        with self.locked() as b:
            fingerprint, replacement, sha256 = self.retirement_fixture(b)
            with patch.object(shutil, 'which', return_value=None):
                self.assert_retirement_refused(b, fingerprint, replacement, sha256)
            original = subprocess.run
            cases = (
                (1, '', 'inspection failed\nsecond line',
                 "exit=1, stdout=empty, stderr=nonempty, first stderr line='inspection failed'"),
                (2, '', '', "exit=2, stdout=empty, stderr=empty, first stderr line=''"),
                (0, 'COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\n'
                    'fixture 123 runner 3r REG 1,1 12 10 /example/held-artifact\n', '',
                 "exit=0, stdout=nonempty, stderr=empty, first stderr line='', holder='fixture' (pid 123)"),
                (1, 'unexpected output', '', "exit=1, stdout=nonempty, stderr=empty, first stderr line=''"),
            )
            for code, stdout, stderr, expected in cases:
                with self.subTest(code=code, stdout=bool(stdout), stderr=bool(stderr)):
                    def failed_inspection(argv, **kwargs):
                        if argv[0] == 'lsof':
                            return subprocess.CompletedProcess(argv, code, stdout, stderr)
                        return original(argv, **kwargs)
                    with patch.object(shutil, 'which', return_value='/fixture/lsof'), \
                            patch.object(subprocess, 'run', side_effect=failed_inspection):
                        message = self.assert_retirement_refused(b, fingerprint, replacement, sha256)
                    self.assertIn(expected, message)
                    self.assertNotIn('second line', message)
                    self.assertNotIn('/example/held-artifact', message)

    def test_unchanged_inputs_reuse_real_artifact_without_builder(self):
        with self.locked() as b:
            first = b.build(); second = b.build()
        self.assertEqual(first['result'], 'BUILT')
        self.assertEqual(second['result'], 'REUSED')
        self.assertEqual((self.repo / 'out/count').read_text(), '1')

    def test_changed_inputs_build_after_owner_acceptance(self):
        self.real_lsof()
        with self.locked() as b:
            first = b.build(); b.promote(first['fingerprint'])
            (self.repo / 'source').write_text('version two')
            second = b.build()
            self.assertEqual(second['result'], 'BUILT')
            self.assertNotEqual(first['fingerprint'], second['fingerprint'])
            self.assertEqual(Path(b.state['current']['path']).read_text(), 'version one')
        self.assertEqual((self.repo / 'out/count').read_text(), '2')

    def test_current_and_candidate_protected_from_plan(self):
        self.real_lsof()
        with self.locked() as b:
            first = b.build(); b.promote(first['fingerprint'])
            (self.repo / 'source').write_text('version two'); b.build()
            plan = b.plan(); self.assertEqual(plan['items'], [])
            b.clean(plan['approval_sha256'])
            self.assertTrue(Path(b.state['current']['path']).exists())
            self.assertTrue(Path(b.state['candidate']['path']).exists())

    def test_candidate_blocks_changed_input_overwrite(self):
        with self.locked() as b:
            first = b.build(); (self.repo / 'source').write_text('new input')
            with self.assertRaisesRegex(m.Refused, 'candidate is protected'): b.build()
            self.assertEqual(Path(first['path']).read_text(), 'version one')

    def test_superseded_requires_exact_approval_and_blocks_more_builds(self):
        # Check the approval/slot rules independently of unrelated host processes.
        # The real open-file refusal is exercised by test_active_open_artifact_refused_then_safe_after_close.
        with self.locked() as b, self.retirement_inspection():
            first = b.build(); b.promote(first['fingerprint'])
            (self.repo / 'source').write_text('version two')
            second = b.build(); b.promote(second['fingerprint'])
            with self.assertRaisesRegex(m.Refused, 'close out'): b.build()
            plan = b.plan(); self.assertEqual(len(plan['items']), 1)
            with self.assertRaises(m.Refused): b.clean('unapproved')
            b.clean(plan['approval_sha256'])
            self.assertEqual(Path(b.state['current']['path']).read_text(), 'version two')
            self.assertFalse((b.store / 'superseded').exists())

    def test_dirty_and_untracked_source_change_identity(self):
        with self.locked() as b:
            first = b.source_identity([])
            (self.repo / 'source').write_text('dirty')
            second = b.source_identity([])
            (self.repo / 'new-source').write_text('untracked')
            third = b.source_identity([])
            self.assertEqual(len({first, second, third}), 3)

    def source_link_fixture(self):
        link = 'Tests/Fixture/Session.swift'
        target = 'visualizer/visualizer/ClaudeVisualizer/Session.swift'
        (self.repo / target).parent.mkdir(parents=True)
        (self.repo / target).write_text('production one\n')
        (self.repo / link).parent.mkdir(parents=True)
        (self.repo / link).symlink_to('../../' + target)
        (self.repo / 'scripts').mkdir()
        (self.repo / 'scripts/source-links.json').write_text(json.dumps({
            'version': 1, 'links': {link: target}}))
        (self.repo / 'scripts/release-allowlist.txt').write_text(
            'Tests\nvisualizer\nscripts/source-links.json\nscripts/release-allowlist.txt\n')
        self.git('add', '.')
        self.git('commit', '-qm', 'authorized source link')
        return link, target

    def test_authorized_source_link_fingerprint_tracks_dirty_target_bytes(self):
        link, target = self.source_link_fixture()
        first = self.manager.source_identity([])
        (self.repo / target).write_text('dirty production two\n')
        second = self.manager.source_identity([])
        self.assertNotEqual(first, second)
        self.assertTrue((self.repo / link).is_symlink())
        self.assertFalse(self.manager.store.exists())

    def test_materialized_public_checkout_fingerprint_and_parity(self):
        link, target = self.source_link_fixture()
        fixture = self.repo / link
        fixture.unlink()
        fixture.write_bytes((self.repo / target).read_bytes())
        self.git('add', link)
        self.git('commit', '-qm', 'materialized public source')
        first = self.manager.source_identity([])
        fixture.write_bytes(b'changed production\n')
        with self.assertRaisesRegex(m.Refused, 'parity mismatch'):
            self.manager.source_identity([])
        (self.repo / target).write_bytes(fixture.read_bytes())
        second = self.manager.source_identity([])
        self.assertNotEqual(first, second)
        fixture.chmod(0o755)
        self.assertNotEqual(second, self.manager.source_identity([]))
        self.assertFalse(self.manager.store.exists())

    def test_source_link_manifest_bytes_and_retarget_change_fingerprint(self):
        link, target = self.source_link_fixture()
        first = self.manager.source_identity([])
        manifest = self.repo / 'scripts/source-links.json'
        value = json.loads(manifest.read_text())
        manifest.write_text(json.dumps(value, indent=2))
        second = self.manager.source_identity([])
        replacement = target.replace('Session.swift', 'Replacement.swift')
        (self.repo / replacement).write_bytes((self.repo / target).read_bytes())
        self.git('add', replacement)
        value['links'][link] = replacement
        manifest.write_text(json.dumps(value))
        (self.repo / link).unlink()
        (self.repo / link).symlink_to('../../' + replacement)
        third = self.manager.source_identity([])
        self.assertEqual(len({first, second, third}), 3)

    def test_undeclared_link_refused_even_with_source_manifest(self):
        self.source_link_fixture()
        (self.repo / 'arbitrary').symlink_to('source')
        with self.assertRaisesRegex(m.Refused, 'symlink'):
            self.manager.source_identity([])

    def test_agent_links_use_only_the_tracked_instructions(self):
        self.source_link_fixture()
        instructions = self.repo / 'AGENTS.md'
        instructions.write_text('one')
        aliases = [self.repo / name for name in ('CLAUDE.md', 'claw.md')]
        for alias in aliases:
            alias.symlink_to('AGENTS.md')
        self.git('add', '.')
        first = self.manager.source_identity([])
        instructions.write_text('two')
        self.assertNotEqual(first, self.manager.source_identity([]))
        for alias in aliases:
            alias.unlink()
            alias.symlink_to('./AGENTS.md')
            with self.assertRaises(m.Refused):
                self.manager.source_identity([])
            alias.unlink()
            alias.symlink_to('AGENTS.md')
        instructions.unlink()
        instructions.symlink_to('source')
        with self.assertRaises(m.Refused):
            self.manager.source_identity([])

    def test_legacy_no_manifest_link_remains_refused(self):
        (self.repo / 'arbitrary').symlink_to('source')
        with self.assertRaisesRegex(m.Refused, 'symlink'):
            self.manager.source_identity([])

    def test_manifest_never_authorizes_artifact_or_output_links(self):
        link, target = self.source_link_fixture()
        with self.assertRaisesRegex(m.Refused, 'symlink'):
            m.inventory(self.repo / link)
        self.config['output'] = link
        with self.assertRaises(m.Refused):
            self.manager.output()
        self.config['output'] = 'out/artifact'
        (self.repo / 'out').mkdir()
        (self.repo / 'out/artifact').symlink_to('../' + target)
        with self.assertRaises(m.Refused):
            self.manager.output()

    def test_source_link_wrong_spelling_dangling_absolute_and_escape_refused(self):
        link, target = self.source_link_fixture()
        fixture = self.repo / link
        for spelling in ('../../source', '../../missing.swift', str(self.repo / target),
                         '../../../outside.swift', '../.././' + target, link):
            with self.subTest(spelling=spelling):
                fixture.unlink()
                fixture.symlink_to(spelling)
                with self.assertRaises(m.Refused):
                    self.manager.source_identity([])

    def test_source_link_nonregular_chain_cycle_directory_hardlink_refused(self):
        link, target = self.source_link_fixture()
        production = self.repo / target
        for kind in ('dangling', 'chain', 'cycle', 'directory', 'fifo', 'hardlink'):
            with self.subTest(kind=kind):
                production.unlink()
                if kind == 'dangling':
                    pass
                elif kind == 'chain':
                    production.symlink_to(self.repo / 'source')
                elif kind == 'cycle':
                    production.symlink_to(self.repo / link)
                elif kind == 'directory':
                    production.mkdir()
                elif kind == 'fifo':
                    os.mkfifo(production)
                elif kind == 'hardlink':
                    os.link(self.repo / 'source', production)
                with self.assertRaises(m.Refused):
                    self.manager.source_identity([])
                if production.is_dir():
                    production.rmdir()
                elif production.exists() or production.is_symlink():
                    production.unlink()
                production.write_text('restored')

    def test_source_link_ancestor_symlink_refused(self):
        self.source_link_fixture()
        fixtures = self.repo / 'Tests'
        fixtures.rename(self.repo / 'MovedTests')
        fixtures.symlink_to('MovedTests', target_is_directory=True)
        with self.assertRaises(m.Refused):
            self.manager.source_identity([])

    def test_source_link_manifest_schema_paths_and_inventory_refused(self):
        link, target = self.source_link_fixture()
        manifest = self.repo / 'scripts/source-links.json'
        for value in ({}, {'version': True, 'links': {link: target}},
                      {'version': 1, 'links': {link: target}, 'extra': True},
                      {'version': 1, 'links': {}},
                      *({'version': 1, 'links': {link: bad}} for bad in (
                          '/' + target, '../' + target, target.replace('/Session', '/./Session'),
                          'visualizer/visualizer/ClaudeVisualizer/.build/Secret.swift',
                          'docs/audit/Secret.swift', 'Tests/Other.swift',
                          target.replace('Session.swift', 'Untracked.swift')))):
            with self.subTest(value=value):
                manifest.write_text(json.dumps(value))
                with self.assertRaises(m.Refused):
                    self.manager.source_identity([])
        manifest.write_text('{"version":1,"links":{"' + link + '":"' + target + '","' + link + '":"' + target + '"}}')
        with self.assertRaisesRegex(m.Refused, 'duplicate'):
            self.manager.source_identity([])

    def test_untracked_manifest_or_target_or_nonallowlisted_target_refused(self):
        link, target = self.source_link_fixture()
        for path in ('scripts/source-links.json', target, link):
            with self.subTest(untracked=path):
                self.git('rm', '--cached', path)
                with self.assertRaises(m.Refused):
                    self.manager.source_identity([])
                self.git('add', path)
        (self.repo / 'scripts/release-allowlist.txt').write_text('Tests\nscripts\n')
        with self.assertRaises(m.Refused):
            self.manager.source_identity([])

    def test_dependency_config_and_toolchain_change_identity(self):
        dep = self.base / 'dependency'; dep.write_text('lock one')
        self.config['inputs'] = [str(dep)]
        with self.locked() as b:
            first = b.source_identity([]); dep.write_text('lock two')
            second = b.source_identity([])
            b.config['configuration'] = 'other'
            third = b.source_identity([])
            b.config['toolchain'] = [[sys.executable, '-c', "print('changed toolchain')"]]
            fourth = b.source_identity([])
        self.assertEqual(len({first, second, third, fourth}), 4)

    def test_tampered_artifact_never_reused_or_deleted(self):
        with self.locked() as b:
            built = b.build(); Path(built['path']).write_text('tampered')
            with self.assertRaises(m.Refused): b.build()
            with self.assertRaises(m.Refused): b.reject(built['fingerprint'])

    def test_unknown_existing_output_never_overwritten(self):
        (self.repo / 'out').mkdir(); (self.repo / 'out/artifact').write_text('unknown')
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'unowned output'): b.build()
        self.assertEqual((self.repo / 'out/artifact').read_text(), 'unknown')

    def test_tracked_output_source_is_protected(self):
        self.config['output'] = 'source'
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'tracked/source'): b.build()

    def test_root_symlink_and_nested_symlink_refused(self):
        link = self.base / 'link'; link.symlink_to(self.repo, target_is_directory=True)
        with self.assertRaises(m.Refused): m.Manager(link, self.config, self.base/'registry2')
        tree = self.base / 'tree'; tree.mkdir(); (tree/'data').symlink_to(self.repo/'source')
        with self.assertRaises(m.Refused): m.inventory(tree)

    def test_hardlinks_and_special_files_refused(self):
        link = self.base/'hard'; os.link(self.repo/'source', link)
        with self.assertRaises(m.Refused): m.inventory(link)
        pipe = self.base/'fifo'; os.mkfifo(pipe)
        with self.assertRaises(m.Refused): m.inventory(pipe)

    def test_active_open_artifact_refused_then_safe_after_close(self):
        self.real_lsof()
        with self.locked() as b:
            result = b.build()
            artifact = Path(result['path'])
            with artifact.open():
                with self.assertRaisesRegex(m.Refused, 'open/in use') as refusal:
                    b.reject(result['fingerprint'])
                self.assertIn('stdout=nonempty', str(refusal.exception))
                self.assertRegex(str(refusal.exception), r", holder=.+ \(pid \d+\)")
            b.reject(result['fingerprint'])
            plan = b.plan()
            self.assertEqual(len(plan['items']), 1)
            with artifact.open():
                with self.assertRaisesRegex(m.Refused, 'open/in use'):
                    b.clean(plan['approval_sha256'])
                self.assertTrue(artifact.is_file())
            b.clean(plan['approval_sha256'])
            self.assertFalse(artifact.exists())

    def test_default_registry_and_lock_survive_profile_home_changes(self):
        common = self.manager.common
        with patch.dict(os.environ, {'HOME': str(self.base / 'profile-one')}):
            first = m.default_registry(common, self.config['name'])
        with patch.dict(os.environ, {'HOME': str(self.base / 'profile-two')}):
            second = m.default_registry(common, self.config['name'])
        self.assertEqual(first, second)
        self.assertEqual(first.parent, self.base / '.visualizer-builds')
        legacy = self.base / ('.tic' + '-tools-builds')
        legacy.mkdir()
        self.assertEqual(m.default_registry(common, self.config['name']).parent, legacy)
        legacy.rmdir()
        owner = m.Manager(self.repo, self.config, first)
        other = m.Manager(self.repo, self.config, second)
        with owner.locked():
            with self.assertRaises(m.Refused):
                with other.locked(): pass

    def test_concurrent_worker_cannot_take_lock(self):
        with self.locked():
            other = m.Manager(self.repo, self.config, self.base/'registry')
            with self.assertRaisesRegex(m.Refused, 'another worker'):
                with other.locked(): pass

    def test_unknown_and_foreign_store_refused(self):
        self.manager.store.mkdir(); (self.manager.store/'foreign').write_text('keep')
        with self.assertRaisesRegex(m.Refused, 'unknown'):
            with self.locked(): pass

    def test_build_failure_is_not_cached_as_verified(self):
        self.real_lsof()
        self.config['verify'] = [[sys.executable, '-c', 'raise SystemExit(9)']]
        with self.locked() as b:
            with self.assertRaises(subprocess.CalledProcessError): b.build()
            self.assertNotIn('candidate', b.state)
            self.assertIn('failed', b.state)
            plan = b.plan(); b.clean(plan['approval_sha256'])
            self.assertNotIn('failed', b.state)

    def test_changed_source_during_build_fails_closed(self):
        self.config['command'] = [sys.executable, '-c', "from pathlib import Path; Path('source').write_text('raced')"]
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'inputs moved'): b.build()
            self.assertNotIn('candidate', b.state)

    def test_stale_cleanup_manifest_refused(self):
        self.real_lsof()
        with self.locked() as b:
            built = b.build(); b.reject(built['fingerprint']); plan = b.plan()
            Path(built['path']).write_text('changed')
            with self.assertRaises(m.Refused): b.clean(plan['approval_sha256'])
            self.assertTrue(Path(built['path']).exists())

    def test_interrupt_keeps_pending_ownership_for_manual_reconciliation(self):
        original = m.run
        def interrupt_builder(argv, **kwargs):
            if argv == self.config['command']:
                raise KeyboardInterrupt()
            return original(argv, **kwargs)
        with self.locked() as b:
            with patch.object(m, 'run', side_effect=interrupt_builder):
                with self.assertRaises(KeyboardInterrupt): b.build()
            self.assertIn('pending', b.state)
            self.assertNotIn('failed', b.state)
            with self.assertRaises(m.Refused): b.plan()

    def test_interrupted_pending_state_is_not_reclaimed(self):
        with self.locked() as b:
            b.state['pending'] = {'pid': 999999}; b.save()
            with self.assertRaises(m.Refused): b.build()
            with self.assertRaises(m.Refused): b.plan()

    def test_missing_lsof_is_fail_closed(self):
        with self.locked() as b:
            built = b.build()
            with patch.object(shutil, 'which', return_value=None):
                with self.assertRaisesRegex(m.Refused, 'lsof'): b.reject(built['fingerprint'])

    def test_symlink_replacement_before_cleanup_refused(self):
        self.real_lsof()
        with self.locked() as b:
            built = b.build(); b.reject(built['fingerprint']); plan = b.plan()
            p=Path(built['path']); p.unlink(); p.symlink_to(self.repo/'source')
            with self.assertRaises(m.Refused): b.clean(plan['approval_sha256'])
            self.assertEqual((self.repo/'source').read_text(), 'version one')

    def test_declared_scratch_is_retired_but_candidate_is_not(self):
        self.real_lsof()
        self.config['scratch'] = ['out/copy']
        self.config['command'] = [sys.executable, '-c',
            "exec(open('builder.py').read()); from pathlib import Path; Path('out/copy').write_text('scratch')"]
        with self.locked() as b:
            built = b.build()
            plan = b.plan()
            self.assertEqual([i['role'] for i in plan['items']], ['scratch'])
            b.clean(plan['approval_sha256'])
            self.assertTrue(Path(built['path']).exists())
            self.assertFalse((self.repo / 'out/copy').exists())
            self.assertEqual(b.build()['result'], 'REUSED')

    def test_unknown_scratch_and_overlaps_are_refused(self):
        self.config['scratch'] = ['out']
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'overlapping'): b.build()
        self.config['scratch'] = ['out/copy']
        (self.repo/'out').mkdir(); (self.repo/'out/copy').write_text('unowned')
        with self.locked() as b:
            with self.assertRaisesRegex(m.Refused, 'unowned scratch'): b.build()

    def test_cli_is_exercised_and_accept_preserves_filename(self):
        self.real_lsof()
        config_path=self.base/'config.json'; config_path.write_text(json.dumps(self.config))
        script=Path(__file__).resolve().parents[1]/'bounded_build.py'
        command=[sys.executable,str(script),'run','--repo',str(self.repo),'--config',str(config_path),'--store',str(self.base/'registry'),'--','--fixture-argument']
        first=json.loads(subprocess.check_output(command,text=True))
        second=json.loads(subprocess.check_output(command,text=True))
        self.assertEqual((first['result'],second['result']),('BUILT','REUSED'))
        with self.locked() as b:
            result=b.promote(first['fingerprint'])
            self.assertEqual(Path(result['path']).name,'artifact')
            self.assertTrue(Path(result['path']).is_file())

    def test_credentials_not_in_child_environment(self):
        with patch.dict(os.environ, {'GH_TOKEN':'test-token','GITHUB_TOKEN':'test-token','UNDECLARED_BUILD_FLAG':'bad'}):
            env = self.manager.environment()
            self.assertNotIn('GH_TOKEN', env); self.assertNotIn('GITHUB_TOKEN', env)
            self.assertNotIn('UNDECLARED_BUILD_FLAG', env)


def spotlight_excluded(path):
    """True when Spotlight skips `path`: it or a folder above it ends in `.noindex`."""
    path = Path(path)
    return any(folder.name.endswith(SPOTLIGHT_EXCLUDED_SUFFIX) for folder in (path, *path.parents))


class FixtureIsolationTests(unittest.TestCase):
    """The real-lsof cases need files no outside process (e.g. Spotlight) may open."""

    def test_every_fixture_file_lives_where_spotlight_does_not_index(self):
        case = BoundedBuildTests('test_credentials_not_in_child_environment')
        case.setUp()
        self.addCleanup(case.doCleanups)
        self.assertTrue(spotlight_excluded(case.base), case.base)
        with case.locked() as b:
            built = b.build()
            self.assertTrue(spotlight_excluded(built['path']), built['path'])
            self.assertTrue(spotlight_excluded(b.store), b.store)
            with case.retirement_inspection():
                promoted = b.promote(built['fingerprint'])
            self.assertTrue(spotlight_excluded(promoted['path']), promoted['path'])

    def test_temporary_folders_come_only_from_the_spotlight_excluded_helper(self):
        """A new plain temp folder here would race with Spotlight again on macOS."""
        tree = ast.parse(Path(__file__).read_text())
        makers = {'TemporaryDirectory', 'mkdtemp', 'NamedTemporaryFile', 'TemporaryFile',
                  'SpooledTemporaryFile', 'mkstemp', 'gettempdir'}
        allowed = {node for function in ast.walk(tree)
                   if isinstance(function, ast.FunctionDef) and function.name == 'fixture_folder'
                   for node in ast.walk(function)}
        stray = [node.lineno for node in ast.walk(tree)
                 if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                 and node.func.attr in makers and node not in allowed]
        self.assertEqual(stray, [], 'create temporary folders with fixture_folder()')
        with fixture_folder() as folder:
            self.assertTrue(Path(folder).name.endswith(SPOTLIGHT_EXCLUDED_SUFFIX), folder)

    def test_spotlight_excluded_checks_every_ancestor(self):
        self.assertTrue(spotlight_excluded('/fixture/bounded-build-x.noindex/repo/out/artifact'))
        self.assertTrue(spotlight_excluded('/fixture/bounded-build-x.noindex'))
        self.assertFalse(spotlight_excluded('/fixture/bounded-build-x/repo/out/artifact'))
        self.assertFalse(spotlight_excluded('/fixture/noindex/artifact.noindexed'))


class HeadroomTests(unittest.TestCase):
    def test_warning_floor_and_hard_floor(self):
        usage = shutil.disk_usage('.')
        for free, reserve, allowed in [(31,0,True),(29,0,True),(19,0,False),(23,4,False),(24,4,True)]:
            with self.subTest(free=free, reserve=reserve):
                with patch.object(shutil, 'disk_usage', return_value=type(usage)(100*2**30,0,free*2**30)):
                    if allowed: self.assertEqual(m.guard('.',reserve), free)
                    else:
                        with self.assertRaises(m.Refused): m.guard('.',reserve)


if __name__ == '__main__':
    unittest.main()
