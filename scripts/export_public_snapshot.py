#!/usr/bin/env python3
"""Export the literal public allowlist from a commit, worktree, or source archive."""
import argparse
import hashlib
import io
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import tarfile
from source_links import (MANIFEST, filesystem_links, no_ancestors, parse_manifest,
                          private_path, read_allowlist, regular, safe_name, selected, spelling)


def audit(root):
    for p in root.rglob('*'):
        name = p.relative_to(root).as_posix()
        if private_path(name) or p.is_symlink():
            raise ValueError(f'private path or symlink in public source: {name}')
    agents = root / 'AGENTS.md'
    if agents.exists():
        text = agents.read_text()
        for marker in ('Session & Flag Tracking', '/session close',
                       'Owner rules for this Mac', 'docs/FEATURE-NOTES.md', 'SESSION.md'):
            if marker in text:
                raise ValueError('AGENTS.md still contains internal operating instructions')


def git(root, *args):
    return subprocess.check_output(['git', '-C', str(root), *args])


def archive_links(tar, paths):
    """Prevalidate every member before writing; never follow a tar link."""
    members = {}
    for member in tar.getmembers():
        name = safe_name(member.name)
        if name in members or not (member.isfile() or member.isdir() or member.issym()):
            raise ValueError('unsafe archive member')
        if not selected(name, paths) and not (member.isdir() and any(
                path.startswith(name + '/') for path in paths)):
            raise ValueError('archive member outside release allowlist')
        members[name] = member
    for name in members:
        for parent in PurePosixPath(name).parents:
            if str(parent) in members and not members[str(parent)].isdir():
                raise ValueError('non-directory archive ancestor')
    links = {}
    if MANIFEST in members:
        if not members[MANIFEST].isfile():
            raise ValueError('nonregular source-link manifest')
        with tar.extractfile(members[MANIFEST]) as source:
            links = parse_manifest(source.read(), paths, set(members))
        for name, target in links.items():
            fixture, production = members[name], members[target]
            if not production.isfile():
                raise ValueError(f'invalid committed source-link pair: {name}')
            if fixture.issym():
                if fixture.linkname != spelling(name, target):
                    raise ValueError(f'invalid committed source-link pair: {name}')
            elif fixture.isfile():
                with tar.extractfile(fixture) as copy, tar.extractfile(production) as original:
                    if copy.read() != original.read():
                        raise ValueError(f'materialized source-link parity mismatch: {name}')
            else:
                raise ValueError(f'invalid committed source-link pair: {name}')
    for name, member in members.items():
        if member.issym() and name not in links:
            raise ValueError(f'unsafe archive member: non-allowlisted symlink {name}')
    return members, links


def export(root, dest, commit=None, worktree=False):
    root = root.absolute()
    dest = dest.absolute()
    no_ancestors(root / '_root_check')
    no_ancestors(dest / '_destination_check')
    if dest.exists():
        raise ValueError('export destination already exists')
    checkout = (root / '.git').exists()
    if commit and worktree:
        raise ValueError('--commit and --worktree are mutually exclusive')
    if (commit or worktree) and not checkout:
        raise ValueError('--commit/--worktree requires a Git checkout')
    if checkout and not worktree:
        revision = git(root, 'rev-parse', '--verify', (commit or 'HEAD') + '^{commit}').decode().strip()
        paths = read_allowlist(git(root, 'show', f'{revision}:scripts/release-allowlist.txt').decode())
        archive = git(root, 'archive', revision, '--', *paths)
        with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
            members, links = archive_links(tar, paths)
            dest.mkdir(parents=True)
            # Only prevalidated regular same-revision members supply bytes.
            # Authorized links become copies; no host link or extractall is used.
            for name, member in members.items():
                target = dest / name
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                else:
                    source_member = members[links[name]] if name in links else member
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with tar.extractfile(source_member) as source, target.open('xb') as output:
                        shutil.copyfileobj(source, output)
                    target.chmod(0o755 if source_member.mode & 0o111 else 0o644)
        print(f'Export source: commit {revision}')
    else:
        paths = read_allowlist(regular(root / 'scripts/release-allowlist.txt').read_text())
        if checkout:
            names = git(root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard').decode().split('\0')
        else:
            audit(root)
            names = [p.relative_to(root).as_posix() for p in root.rglob('*') if p.is_file()]
            extra = [name for name in names if not selected(name, paths)]
            if extra:
                raise ValueError(f'file outside release allowlist in source archive: {extra[0]}')
        links = {}
        manifest_path = root / MANIFEST
        no_ancestors(manifest_path)
        if manifest_path.exists() or manifest_path.is_symlink():
            tracked = set(git(root, 'ls-files', '-z', '--cached').decode().split('\0')) if checkout else set(names)
            if checkout and git(root, 'rev-parse', '--show-toplevel').decode().strip() != str(root):
                raise ValueError('use exact repository root for source links')
            links = filesystem_links(root, tracked, materialized=not checkout)
        dest.mkdir(parents=True)
        for name in sorted(set(names)):
            if not name or not selected(name, paths):
                continue
            safe_name(name)
            source = root / links.get(name, name)
            no_ancestors(source)
            if source.is_symlink():
                raise ValueError(f'symlink in public source: {name}')
            if not source.exists():  # tracked worktree deletion
                continue
            regular(source)
            target = dest / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, target)
        print('Export source: uncommitted worktree (dry run only)' if checkout else 'Export source: history-free source archive')
    for path in paths:
        if not (dest / path).exists():
            raise ValueError(f'allowlisted path missing from source: {path}')
    audit(dest)
    files = sorted(p for p in dest.rglob('*') if p.is_file())
    manifest = hashlib.sha256()
    for p in files:
        manifest.update(p.relative_to(dest).as_posix().encode() + b'\0' + hashlib.sha256(p.read_bytes()).digest())
    print(f'export file count: {len(files)}')
    print(f'export manifest:   {manifest.hexdigest()}')


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('destination', type=Path)
    ap.add_argument('--root', type=Path, default=Path(__file__).resolve().parent.parent)
    modes = ap.add_mutually_exclusive_group()
    modes.add_argument('--commit')
    modes.add_argument('--worktree', action='store_true', help='review uncommitted bytes; never publish this mode')
    a = ap.parse_args()
    try:
        export(a.root, a.destination, a.commit, a.worktree)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        ap.exit(1, f'FAIL: {error}\n')


if __name__ == '__main__':
    main()
