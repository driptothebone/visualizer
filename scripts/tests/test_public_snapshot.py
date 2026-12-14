"""Hermetic export tests: no Git writes, network, app, or listener required."""
from dataclasses import replace
import importlib.util
import io
from pathlib import Path
import hashlib
import json
import os
import stat
import sys
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import tarfile

SCRIPT = Path(__file__).resolve().parents[1] / 'export_public_snapshot.py'
sys.path.insert(0, str(SCRIPT.parent))
import scan_release_privacy as privacy

spec = importlib.util.spec_from_file_location('snapshot', SCRIPT)
snapshot = importlib.util.module_from_spec(spec)
spec.loader.exec_module(snapshot)


class PublicSnapshotTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        # macOS's default TMPDIR sits under a symlinked system folder. The export
        # refuses any symlinked ancestor, so fixtures live under the resolved
        # path (#111); test_symlinked_ancestor_of_root_refused keeps the refusal.
        self.base = Path(self.tmp.name).resolve()
        self.root = self.base / 'archive with spaces'
        self.root.mkdir()
        (self.root / 'scripts').mkdir()
        (self.root / 'README.md').write_text('Public source\n')
        (self.root / 'scripts/release-allowlist.txt').write_text('README.md\nscripts/release-allowlist.txt\n')
        self.dest = self.base / 'export'

    def test_archive_needs_no_git(self):
        with patch.object(snapshot, 'git', side_effect=AssertionError('Git called')):
            snapshot.export(self.root, self.dest)
        self.assertEqual((self.dest / 'README.md').read_text(), 'Public source\n')
        self.assertFalse((self.dest / '.git').exists())

    def test_archive_rejects_unlisted_material(self):
        (self.root / 'private-notes.md').write_text('notes')
        with self.assertRaisesRegex(ValueError, 'outside release allowlist'):
            snapshot.export(self.root, self.dest)

    def test_private_paths_even_under_allowed_directory(self):
        for path in ('docs/audit/report.md', 'docs/PLAN-new.md', 'SESSION.md',
                     'docs/MAC_MINI_SETUP.md', '.git/config'):
            self.assertTrue(snapshot.private_path(path), path)

    def test_ideas_rejected_by_allowlist_and_public_tree_audit(self):
        self.assertNotIn('IDEAS.md', snapshot.read_allowlist(SCRIPT.with_name('release-allowlist.txt').read_text()))
        with self.assertRaisesRegex(ValueError, 'unsafe release allowlist entry: IDEAS.md'):
            snapshot.read_allowlist('README.md\nIDEAS.md\n')
        (self.root / 'IDEAS.md').write_text('# Ideas\n')
        with self.assertRaisesRegex(ValueError, 'private path.*IDEAS.md'):
            snapshot.audit(self.root)

    def test_internal_agents_refused_public_agents_allowed(self):
        agents = self.root / 'AGENTS.md'
        agents.write_text('## Session & Flag Tracking\n')
        with self.assertRaisesRegex(ValueError, 'internal operating'):
            snapshot.audit(self.root)
        agents.write_text('# Contributing\nRun the regression suite.\n')
        snapshot.audit(self.root)

    def test_symlinks_refused(self):
        (self.root / 'link').symlink_to(self.root / 'README.md')
        with self.assertRaisesRegex(ValueError, 'symlink'):
            snapshot.audit(self.root)

    def test_symlinked_ancestor_of_root_refused(self):
        # The same shape as an unresolved macOS TMPDIR (symlinked system folder):
        # resolving the fixture base must not loosen the export's refusal.
        alias = self.base / 'alias'
        alias.symlink_to(self.base, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'ancestor symlink refused'):
            snapshot.export(alias / self.root.name, self.dest)
        with self.assertRaisesRegex(ValueError, 'ancestor symlink refused'):
            snapshot.export(self.root, alias / 'export-through-alias')
        self.assertFalse(self.dest.exists())
        self.assertFalse((self.base / 'export-through-alias').exists())

    def test_allowlist_rejects_escape_and_catchall(self):
        for path in ('../private', '/private', '.', 'docs/*', './README.md', 'README.md\nREADME.md'):
            with self.assertRaises(ValueError, msg=path):
                snapshot.read_allowlist(path)

    def test_worktree_selects_current_bytes_and_omits_private_files(self):
        (self.root / '.git').write_text('gitdir: external')
        (self.root / 'SESSION.md').write_text('private')
        (self.root / 'IDEAS.md').write_text('# Ideas\n')
        names = b'README.md\0SESSION.md\0IDEAS.md\0scripts/release-allowlist.txt\0'
        with patch.object(snapshot, 'git', return_value=names):
            snapshot.export(self.root, self.dest, worktree=True)
        self.assertFalse((self.dest / 'SESSION.md').exists())
        self.assertFalse((self.dest / 'IDEAS.md').exists())
        self.assertTrue((self.dest / 'README.md').exists())

    def test_commit_uses_allowlist_from_same_revision(self):
        (self.root / '.git').write_text('gitdir: external')
        (self.root / 'scripts/release-allowlist.txt').write_text('private-notes.md\n')
        allow = b'README.md\nscripts/release-allowlist.txt\n'
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode='w') as tar:
            for name, data in [('README.md', b'committed'), ('scripts/release-allowlist.txt', allow)]:
                member = tarfile.TarInfo(name)
                member.size = len(data)
                tar.addfile(member, io.BytesIO(data))
        with patch.object(snapshot, 'git', side_effect=[b'abc123\n', allow, buf.getvalue()]) as run:
            snapshot.export(self.root, self.dest)
        self.assertEqual((self.dest / 'README.md').read_text(), 'committed')
        self.assertIn('abc123:scripts/release-allowlist.txt', run.call_args_list[1].args)

    def test_shell_archive_gate_propagates_scan_failure(self):
        # Exercise system Bash's empty argument-array path and EXIT cleanup.
        import shutil
        for name in ('export_public_snapshot.py', 'source_links.py', 'verify_fresh_snapshot.sh'):
            shutil.copy2(SCRIPT.with_name(name), self.root / 'scripts' / name)
        (self.root / 'scripts/scan_release_privacy.py').write_text('raise SystemExit(73)\n')
        (self.root / 'scripts/release-allowlist.txt').write_text('README.md\nscripts\n')
        # The gate makes its scratch folder under $TMPDIR; give it the resolved
        # base so an inherited, unresolved macOS TMPDIR is not the subject here.
        # Python must not write bytecode caches into the copied archive, or the
        # privacy scan would (rightly) refuse the cache folder.
        result = subprocess.run(['bash', str(self.root / 'scripts/verify_fresh_snapshot.sh')],
                                cwd=self.root, capture_output=True, text=True,
                                env=dict(os.environ, TMPDIR=str(self.base),
                                         PYTHONDONTWRITEBYTECODE='1'))
        self.assertEqual(result.returncode, 73, result.stdout + result.stderr)
        self.assertIn('history-free source archive', result.stdout)
        self.assertNotIn('PASSED', result.stdout)

    def test_publisher_refuses_failed_archive_gate(self):
        publisher = SCRIPT.with_name('publish-public.py')
        if not publisher.exists():
            self.skipTest('publisher is private release tooling')
        spec = importlib.util.spec_from_file_location('publisher', publisher)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with patch.object(module, 'app_name', return_value='visualizer'), \
             patch.object(module, 'run', return_value='fixture export'), \
             patch.object(module, 'scan_tree', return_value=[]), \
             patch.object(module, 'terms', return_value=[b'fixture-private-word']), \
             patch.object(module.subprocess, 'run', return_value=subprocess.CompletedProcess([], 73)):
            with self.assertRaisesRegex(SystemExit, 'gate failed.*73'):
                module.export(self.root, worktree=True)

    def test_publisher_worktree_cannot_push(self):
        publisher = SCRIPT.with_name('publish-public.py')
        if not publisher.exists():
            self.skipTest('publisher is private release tooling')
        result = subprocess.run(['python3', str(publisher), '--worktree', '--push'], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('dry-run only', result.stderr)


class SourcePrivacyTests(unittest.TestCase):
    def reviewed_matches(self, path, patterns):
        # Scan the real fixture before applying any exceptions.
        data = (SCRIPT.parents[1] / path).read_bytes()
        with tempfile.TemporaryDirectory() as folder:
            copy = Path(folder) / path
            copy.parent.mkdir(parents=True)
            copy.write_bytes(data)
            scanner = privacy.Scanner(kind='release-tree')
            scanner.scan(Path(folder))
            findings = scanner.finish().findings
        self.assertCountEqual([hit.pattern for hit in findings], patterns)
        reviews = privacy.load_allowlist(SCRIPT.with_name('release-privacy-source-allowlist.json'))
        for hit in findings:
            entry = reviews.match(hit)
            self.assertIsNotNone(entry)
            self.assertEqual((entry.path_glob, entry.rule, entry.match_sha256),
                             (path, 'forbidden_value', hit.match_sha256))
            self.assertIsNone(reviews.match(replace(hit, path='other', root_relative_path='other')))
            self.assertIsNone(reviews.match(replace(hit, rule='credential_shape')))
            self.assertIsNone(reviews.match(replace(hit, matched=hit.matched + 'x')))
        return data, findings

    def test_swift_member_access_reviews_are_exact(self):
        self.reviewed_matches('Tests/CollectorLinuxTests/DecemberPricingBoundaryTests.swift',
                              ['claude_profile', 'claude_profile', 'hermes_profile'])
        self.reviewed_matches('Tests/PeerSessionViewTests/SharedExportBackgroundTasks25Tests.swift',
                              ['claude_profile'])

    def test_retro_image_review_only_covers_compressed_bytes(self):
        data, findings = self.reviewed_matches('Tests/Fixtures/dashboard-screenshots/retro-desktop.png',
                                               ['openai_key_prefix'] * 2)
        fragment = findings[0].matched.encode().lower()
        # Count raw occurrences too, since the scanner reports once per line.
        self.assertEqual(data.lower().count(fragment), 2)
        offset = 8  # Skip the PNG signature.
        compressed_hits = 0
        while offset < len(data):
            size = int.from_bytes(data[offset:offset + 4], 'big')
            if data[offset + 4:offset + 8] == b'IDAT':
                compressed_hits += data[offset + 8:offset + 8 + size].lower().count(fragment)
            offset += size + 12  # length, chunk type, payload and CRC
        self.assertEqual(compressed_hits, 2)


class SourceLinkSnapshotTests(unittest.TestCase):
    root: Path
    dest: Path
    setUp = PublicSnapshotTests.setUp

    def git_real(self, *args):
        return subprocess.check_output(['git', '-C', str(self.root), *args], stderr=subprocess.STDOUT)

    def source_link_fixture(self):
        self.link = 'Tests/Fixture/Session.swift'
        self.target = 'visualizer/visualizer/ClaudeVisualizer/Session.swift'
        (self.root / self.target).parent.mkdir(parents=True)
        (self.root / self.target).write_bytes(b'committed production\n')
        (self.root / self.link).parent.mkdir(parents=True)
        (self.root / self.link).symlink_to('../../' + self.target)
        (self.root / 'scripts/source-links.json').write_text(json.dumps({
            'version': 1, 'links': {self.link: self.target}}))
        (self.root / 'scripts/release-allowlist.txt').write_text(
            'README.md\nTests\nvisualizer\nscripts/source-links.json\nscripts/release-allowlist.txt\n')
        self.git_real('init', '-q')
        self.git_real('config', 'user.name', 'Source Link Fixture')
        self.git_real('config', 'user.email', 'source-link@example.invalid')
        self.git_real('add', '.')
        self.git_real('commit', '-qm', 'sandbox source link')

    def source_hashes(self, root):
        return {p.relative_to(root).as_posix(): hashlib.sha256(
            os.readlink(p).encode() if p.is_symlink() else p.read_bytes()).hexdigest()
            for p in root.rglob('*') if (p.is_file() or p.is_symlink())
            and '.git' not in p.relative_to(root).parts}

    def test_clean_and_dirty_worktree_materialize_current_bytes_without_source_changes(self):
        self.source_link_fixture()
        for dirty in (False, True):
            with self.subTest(dirty=dirty):
                if dirty:
                    (self.root / self.target).write_bytes(b'dirty production\n')
                before = self.source_hashes(self.root)
                dest = self.dest.with_name('dirty-export' if dirty else 'clean-export')
                snapshot.export(self.root, dest, worktree=True)
                expected = (self.root / self.target).read_bytes()
                self.assertEqual((dest / self.link).read_bytes(), expected)
                self.assertEqual((dest / self.target).read_bytes(), expected)
                self.assertFalse(any(p.is_symlink() for p in dest.rglob('*')))
                self.assertEqual(before, self.source_hashes(self.root))

    def test_history_free_reexport_preserves_all_bytes_and_checks_parity(self):
        self.source_link_fixture()
        before = self.source_hashes(self.root)
        snapshot.export(self.root, self.dest)
        self.assertEqual(before, self.source_hashes(self.root))
        reexport = self.dest.with_name('reexport')
        with patch.object(snapshot, 'git', side_effect=AssertionError('history-free Git call')):
            snapshot.export(self.dest, reexport)
        self.assertEqual(self.source_hashes(self.dest), self.source_hashes(reexport))
        (self.dest / self.link).write_bytes(b'tampered fixture')
        with self.assertRaisesRegex(ValueError, 'parity mismatch'):
            snapshot.export(self.dest, self.dest.with_name('mismatched-export'))
        self.assertFalse(self.dest.with_name('mismatched-export').exists())

    def test_materialized_public_git_clone_exports_and_refuses_drift(self):
        self.source_link_fixture()
        snapshot.export(self.root, self.dest)
        self.root = self.dest
        self.git_real('init', '-q')
        self.git_real('config', 'user.name', 'Public Source Fixture')
        self.git_real('config', 'user.email', 'public-source@example.invalid')
        self.git_real('add', '.')
        self.git_real('commit', '-qm', 'materialized public source')
        clone = self.dest.with_name('public-clone')
        subprocess.check_call(['git', 'clone', '-q', str(self.root), str(clone)])
        before = self.source_hashes(clone)
        for worktree in (False, True):
            output = self.dest.with_name('cloned-export-' + str(worktree))
            snapshot.export(clone, output, worktree=worktree)
            self.assertEqual(before, self.source_hashes(output))
        self.assertEqual(before, self.source_hashes(clone))
        self.root = clone
        (clone / self.link).write_bytes(b'drifted fixture')
        with self.assertRaisesRegex(ValueError, 'parity mismatch'):
            snapshot.export(clone, self.dest.with_name('dirty-clone-export'), worktree=True)
        self.git_real('config', 'user.name', 'Public Source Fixture')
        self.git_real('config', 'user.email', 'public-source@example.invalid')
        self.git_real('add', self.link)
        self.git_real('commit', '-qm', 'mismatched public fixture')
        with self.assertRaisesRegex(ValueError, 'parity mismatch'):
            snapshot.export(clone, self.dest.with_name('drifted-commit-export'))

    def test_mismatched_regular_fixture_refused_in_git_worktree(self):
        self.source_link_fixture()
        fixture = self.root / self.link
        fixture.unlink()
        fixture.write_bytes(b'different bytes')
        with self.assertRaisesRegex(ValueError, 'parity mismatch'):
            snapshot.export(self.root, self.dest, worktree=True)
        self.assertFalse(self.dest.exists())

    def test_link_spelling_refused_in_worktree_and_real_commits(self):
        self.source_link_fixture()
        for bad in ('../../README.md', '../../missing.swift', str(self.root / self.target),
                    '../../../outside.swift', '../.././' + self.target):
            with self.subTest(spelling=bad):
                fixture = self.root / self.link
                fixture.unlink()
                fixture.symlink_to(bad)
                with self.assertRaises(ValueError):
                    snapshot.export(self.root, self.dest, worktree=True)
                self.git_real('add', self.link)
                self.git_real('commit', '-qm', 'sandbox forbidden spelling')
                with self.assertRaises(ValueError):
                    snapshot.export(self.root, self.dest)
                self.assertFalse(self.dest.exists())

    def test_nonregular_target_chain_cycle_directory_fifo_hardlink_refused(self):
        self.source_link_fixture()
        target = self.root / self.target
        for kind in ('dangling', 'chain', 'cycle', 'directory', 'fifo', 'hardlink'):
            with self.subTest(kind=kind):
                target.unlink()
                if kind == 'chain':
                    target.symlink_to(self.root / 'README.md')
                elif kind == 'cycle':
                    target.symlink_to(self.root / self.link)
                elif kind == 'directory':
                    target.mkdir()
                elif kind == 'fifo':
                    os.mkfifo(target)
                elif kind == 'hardlink':
                    os.link(self.root / 'README.md', target)
                with self.assertRaises((ValueError, OSError)):
                    snapshot.export(self.root, self.dest, worktree=True)
                self.assertFalse(self.dest.exists())
                if target.is_dir():
                    target.rmdir()
                elif target.exists() or target.is_symlink():
                    target.unlink()
                target.write_bytes(b'restored production\n')

    def test_fixture_and_target_ancestor_links_refused(self):
        self.source_link_fixture()
        for name in ('Tests', 'visualizer'):
            with self.subTest(ancestor=name):
                path = self.root / name
                moved = self.root / ('moved-' + name)
                path.rename(moved)
                path.symlink_to(moved.name, target_is_directory=True)
                with self.assertRaises(ValueError):
                    snapshot.export(self.root, self.dest, worktree=True)
                self.assertFalse(self.dest.exists())
                path.unlink()
                moved.rename(path)

    def test_private_nonallowlisted_and_untracked_manifest_endpoints_refused(self):
        self.source_link_fixture()
        manifest = self.root / 'scripts/source-links.json'
        for target in ('visualizer/visualizer/ClaudeVisualizer/.build/Secret.swift',
                       '../outside.swift', '/' + self.target, './' + self.target,
                       'visualizer/visualizer/ClaudeVisualizer/Untracked.swift'):
            with self.subTest(target=target):
                manifest.write_text(json.dumps({'version': 1, 'links': {self.link: target}}))
                with self.assertRaises(ValueError):
                    snapshot.export(self.root, self.dest, worktree=True)
                self.assertFalse(self.dest.exists())
        manifest.write_text(json.dumps({'version': 1, 'links': {self.link: self.target}}))
        self.git_real('rm', '--cached', self.target)
        with self.assertRaisesRegex(ValueError, 'not tracked/allowlisted'):
            snapshot.export(self.root, self.dest, worktree=True)
        self.git_real('add', self.target)
        (self.root / 'scripts/release-allowlist.txt').write_text('README.md\nTests\nscripts\n')
        with self.assertRaisesRegex(ValueError, 'not tracked/allowlisted'):
            snapshot.export(self.root, self.dest, worktree=True)

    def test_undeclared_and_legacy_links_remain_refused(self):
        self.source_link_fixture()
        extra = self.root / 'Tests/Fixture/Extra.swift'
        extra.symlink_to('../../' + self.target)
        self.git_real('add', '.')
        self.git_real('commit', '-qm', 'sandbox unauthorized link')
        for worktree in (False, True):
            with self.subTest(worktree=worktree), self.assertRaises(ValueError):
                snapshot.export(self.root, self.dest.with_name('unauthorized-' + str(worktree)), worktree=worktree)
        extra.unlink()
        (self.root / 'scripts/source-links.json').unlink()
        with self.assertRaisesRegex(ValueError, 'symlink'):
            snapshot.export(self.root, self.dest, worktree=True)

    def test_malicious_tar_members_are_prevalidated_without_any_output(self):
        self.source_link_fixture()
        allow = (self.root / 'scripts/release-allowlist.txt').read_bytes()
        manifest = (self.root / 'scripts/source-links.json').read_bytes()
        for attack in ('duplicate', 'traversal', 'absolute', 'ancestor', 'hardlink',
                       'fifo', 'private', 'unlisted', 'dangling', 'chain', 'missing-manifest'):
            with self.subTest(attack=attack):
                buf = io.BytesIO()
                with tarfile.open(fileobj=buf, mode='w') as tar:
                    def add_file(name, data):
                        member = tarfile.TarInfo(name)
                        member.size = len(data)
                        tar.addfile(member, io.BytesIO(data))
                    add_file('README.md', b'public')
                    add_file('scripts/release-allowlist.txt', allow)
                    if attack != 'missing-manifest':
                        add_file('scripts/source-links.json', manifest)
                    if attack != 'dangling':
                        if attack == 'chain':
                            member = tarfile.TarInfo(self.target)
                            member.type = tarfile.SYMTYPE
                            member.linkname = 'README.md'
                            tar.addfile(member)
                        else:
                            add_file(self.target, b'production')
                    fixture = tarfile.TarInfo(self.link)
                    fixture.type = tarfile.SYMTYPE
                    fixture.linkname = '../../' + self.target
                    tar.addfile(fixture)
                    if attack == 'duplicate':
                        add_file('README.md', b'overwrite')
                    elif attack == 'traversal':
                        add_file('../escape', b'escape')
                    elif attack == 'absolute':
                        add_file('/escape', b'escape')
                    elif attack == 'ancestor':
                        add_file('Tests', b'not a directory')
                    elif attack in ('hardlink', 'fifo'):
                        member = tarfile.TarInfo('Tests/evil')
                        member.type = tarfile.LNKTYPE if attack == 'hardlink' else tarfile.FIFOTYPE
                        member.linkname = 'README.md'
                        tar.addfile(member)
                    elif attack == 'private':
                        add_file('visualizer/.build/private', b'private')
                    elif attack == 'unlisted':
                        add_file('not-allowed', b'private')
                with patch.object(snapshot, 'git', side_effect=[b'abc123\n', allow, buf.getvalue()]):
                    with self.assertRaises(ValueError):
                        snapshot.export(self.root, self.dest)
                self.assertFalse(self.dest.exists())

    def test_commit_materializes_same_revision_bytes_not_dirty_worktree(self):
        self.source_link_fixture()
        revision = self.git_real('rev-parse', 'HEAD').decode().strip()
        (self.root / self.target).write_bytes(b'dirty production\n')
        # The dirty manifest and spelling must not affect the pinned commit.
        (self.root / 'scripts/source-links.json').write_text('{}')
        (self.root / self.link).unlink()
        (self.root / self.link).symlink_to('/nonexistent')
        before = self.source_hashes(self.root)
        snapshot.export(self.root, self.dest, commit=revision)
        for name in (self.link, self.target):
            p = self.dest / name
            self.assertTrue(stat.S_ISREG(p.lstat().st_mode))
            self.assertEqual(p.read_bytes(), b'committed production\n')
        self.assertFalse(any(p.is_symlink() for p in self.dest.rglob('*')))
        self.assertEqual(before, self.source_hashes(self.root))


if __name__ == '__main__':
    unittest.main()
