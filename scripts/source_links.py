"""Reviewed fixture and instruction links. Never authorizes artifact links."""
import json
import os
from pathlib import Path, PurePosixPath
import stat

MANIFEST = 'scripts/source-links.json'
PRIVATE_PARTS = {'.git', '.claude', '.agents', '.hermes', 'worktrees', '__pycache__',
                 '.build', '.bounded-output', '.bounded-cache'}
PRIVATE_FILES = {'CLAUDE.md', 'claw.md', 'IDEAS.md', 'SESSION.md', 'flags.md', 'watching.md', 'FEATURE-NOTES.md',
                 'MAC_MINI_SETUP.md', 'ARMY_TEST_CHECKLIST.md', 'DISTRIBUTION_AND_MONETIZATION.md',
                 'productization-plan.md'}


def private_path(name):
    p = PurePosixPath(name)
    return (bool(set(p.parts) & PRIVATE_PARTS) or p.name in PRIVATE_FILES
            or p.name.startswith(('PLAN', 'RECEIPT-', 'BRIEF-'))
            or p.parts[:2] == ('docs', 'audit'))


def safe_name(name):
    if not isinstance(name, str):
        raise ValueError('source path must be a string')
    p = PurePosixPath(name)
    if (p.is_absolute() or '..' in p.parts or str(p) != name or name == '.'
            or any(c in name for c in '*?[\\\0\n\r') or private_path(name)):
        raise ValueError(f'unsafe source path: {name}')
    return name


def read_allowlist(text):
    paths = [line.strip() for line in text.splitlines()
             if line.strip() and not line.lstrip().startswith('#')]
    if not paths or len(paths) != len(set(paths)):
        raise ValueError('empty or duplicate release allowlist')
    for name in paths:
        try:
            safe_name(name)
        except ValueError:
            raise ValueError(f'unsafe release allowlist entry: {name}') from None
    return paths


def selected(name, paths):
    return any(name == path or name.startswith(path + '/') for path in paths)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'duplicate source-link manifest key: {key}')
        result[key] = value
    return result


def parse_manifest(data, paths, tracked):
    value = json.loads(data, object_pairs_hook=unique_object)
    if (not isinstance(value, dict) or set(value) != {'version', 'links'}
            or type(value['version']) is not int or value['version'] != 1
            or not isinstance(value['links'], dict) or not value['links']):
        raise ValueError('invalid source-link manifest schema')
    links = value['links']
    for name, target in links.items():
        safe_name(name)
        safe_name(target)
        if (not name.startswith('Tests/') or not name.endswith('.swift')
                or not target.startswith('visualizer/visualizer/ClaudeVisualizer/')
                or not target.endswith('.swift')):
            raise ValueError('source links require fixture and canonical production Swift paths')
        for endpoint in (MANIFEST, 'scripts/release-allowlist.txt', name, target):
            if endpoint not in tracked or not selected(endpoint, paths):
                raise ValueError(f'source-link endpoint not tracked/allowlisted: {endpoint}')
    return links


def spelling(name, target):
    # This is lexical, not resolve(): only the reviewed pair determines the link.
    return os.path.relpath(target, str(PurePosixPath(name).parent))


def no_ancestors(path):
    for item in path.parents:
        if item.is_symlink():
            raise ValueError(f'ancestor symlink refused: {item}')


def regular(path):
    no_ancestors(path)
    mode = path.lstat()
    if not stat.S_ISREG(mode.st_mode) or mode.st_nlink != 1:
        raise ValueError(f'nonregular/hard-linked source refused: {path}')
    return path


def filesystem_links(root, tracked, materialized=False):
    """Validate reviewed links or byte-identical copies, including public Git clones.

    History-free archives require copies; a checkout may contain either form.
    Both forms retain the same declared, tracked, regular-source boundary.
    """
    root = Path(root).absolute()
    no_ancestors(root / '_root_check')
    manifest = root / MANIFEST
    no_ancestors(manifest)
    if not manifest.exists() and not manifest.is_symlink():
        return {}
    regular(manifest)
    allowlist = regular(root / 'scripts/release-allowlist.txt')
    paths = read_allowlist(allowlist.read_text())
    links = parse_manifest(manifest.read_bytes(), paths, tracked)
    # Checkout-only agent aliases. They are excluded from the source export,
    # and pass the same exact-spelling and regular-target checks as fixtures.
    if not materialized and 'AGENTS.md' in tracked:
        for name in ('CLAUDE.md', 'claw.md'):
            if name in tracked and (root / name).is_symlink():
                links[name] = 'AGENTS.md'
    for name, target in links.items():
        fixture = root / name
        production = regular(root / target)
        no_ancestors(fixture)
        if materialized or not fixture.is_symlink():
            regular(fixture)
            if fixture.read_bytes() != production.read_bytes():
                raise ValueError(f'materialized source-link parity mismatch: {name}')
        elif not fixture.is_symlink() or os.readlink(fixture) != spelling(name, target):
            raise ValueError(f'source-link spelling mismatch: {name}')
    return links
