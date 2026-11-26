#!/usr/bin/env python3
"""Explicit Developer ID checks and copy-only notarization orchestration.

No credential provisioning. Notarization is NEVER submitted without --submit.
This tool is not a managed-build/installation/publication bypass.
"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

from bounded_build import Refused, guard

REPO = Path(__file__).resolve().parents[1]
ARCHS = ("arm64", "x86_64")


def run(*args):
    return subprocess.run([str(a) for a in args], check=True, capture_output=True).stdout


def config():
    if os.environ.get("VISUALIZER_DISTRIBUTION_MODE", "local") != "developer-id":
        raise ValueError("requires explicit VISUALIZER_DISTRIBUTION_MODE=developer-id")
    identity = os.environ.get("VISUALIZER_SIGN_IDENTITY", "")
    team = os.environ.get("VISUALIZER_TEAM_ID", "")
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise ValueError("explicit public VISUALIZER_TEAM_ID must be ten uppercase letters/digits")
    if not re.fullmatch(r"Developer ID Application: [^\r\n\"]+ \(" + team + r"\)", identity):
        raise ValueError("explicit full Developer ID Application common name must match the selected team")
    return identity, team


def verify(app):
    identity, team = config()
    app = Path(app)
    # No runtime exceptions are approved. Both binaries must have empty entitlements.
    targets = (app, app / "Contents/Resources/visualizer-api")
    exe = app / "Contents/MacOS/visualizer"
    for binary in (exe, targets[1]):
        if not binary.is_file() or binary.is_symlink() or not os.access(binary, os.X_OK):
            raise ValueError(f"missing, symlinked or non-executable shipping binary: {binary}")
        if set(run("lipo", "-archs", binary).decode().split()) != set(ARCHS):
            raise ValueError(f"wrong shipping architectures: {binary}")
    # A display-name match alone is not trust: require the Apple anchor and the
    # Developer ID Application leaf extension as well as explicit CN + team OU.
    requirement = ("=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
                   f" and certificate leaf[subject.OU] = {json.dumps(team)}"
                   f" and certificate leaf[subject.CN] = {json.dumps(identity)}")
    for target in targets:
        run("codesign", "--verify", "--deep", "--strict", "--all-architectures", "-R", requirement, target)
        for arch in ARCHS:
            details = subprocess.run(["codesign", "-d", "--arch", arch, "--verbose=4", str(target)],
                                     check=True, capture_output=True)
            text = (details.stdout + details.stderr).decode()
            authorities = re.findall(r"^Authority=(.+)$", text, re.M)
            teams = re.findall(r"^TeamIdentifier=(.+)$", text, re.M)
            timestamps = re.findall(r"^Timestamp=(.+)$", text, re.M)
            if (not authorities or authorities[0] != identity or len(authorities) < 2
                    or teams != [team] or "Signature=adhoc" in text):
                raise ValueError(f"wrong Developer ID signer/team: {target} ({arch})")
            if not re.search(r"^CodeDirectory .*flags=0x[0-9a-f]+\([^\n)]*\bruntime\b", text, re.M):
                raise ValueError(f"hardened runtime missing: {target} ({arch})")
            if len(timestamps) != 1 or timestamps[0].strip().lower() in ("", "none", "not set"):
                raise ValueError(f"secure timestamp missing: {target} ({arch})")
            entitlements = run("codesign", "-d", "--arch", arch, "--entitlements", ":-", target)
            if entitlements.strip() and plistlib.loads(entitlements) != {}:
                raise ValueError(f"unapproved entitlements: {target} ({arch})")


def new_output(output, source=None):
    raw = Path(output).absolute()
    # Check BEFORE resolve: a dangling link otherwise becomes a seemingly NEW
    # target. Reject linked parents too; never create through an output alias.
    if any(p.is_symlink() for p in (raw, *raw.parents)):
        raise ValueError("output and its parents must not be symlinks (including dangling links)")
    destination = raw.resolve()
    def within(parent):
        prefix = tuple(part.casefold() for part in Path(parent).parts)
        return tuple(part.casefold() for part in destination.parts[:len(prefix)]) == prefix
    if (within(REPO) or (source and within(source))
            or any(p.name.casefold() in {'applications', '.tic-tools-builds', '.bounded-output', '.bounded-cache'}
                   or p.suffix.casefold() == '.app' or (p / '.git').exists()
                   for p in (destination, *destination.parents))
            or destination.exists()):
        raise ValueError("output must be a NEW directory outside source, repository and Applications/app bundles")
    return destination


def reserve_staging(source, destination, archive=False):
    # Reserve on the OUTPUT filesystem before mkdir/copy/sign/upload. Include
    # logical (not allocated/sparse) bytes, block rounding and per-entry overhead.
    entries = [source, *source.rglob('*')] if source.is_dir() else [source]
    size = sum(((p.lstat().st_size + 4095) // 4096 + 1) * 4096 for p in entries)
    # App submission keeps both the copied app and ZIP; 3x allows ZIP expansion
    # and metadata. DMG is uploaded directly, with no second archive/copy.
    reserve = ((3 if archive else 1) * size + 64 * 2**20) / 2**30
    ancestor = destination.parent
    while not ancestor.exists():
        ancestor = ancestor.parent
    guard(ancestor, reserve)


def submission_options(submit, profile):
    if submit and not profile:
        raise ValueError("--submit requires explicit --keychain-profile (an existing owner-configured profile)")
    if profile and not submit:
        raise ValueError("--keychain-profile requires --submit; default does not access credentials")


def notarize(app, output, submit=False, profile=None):
    config()
    submission_options(submit, profile)
    source = Path(app).resolve(strict=True)
    # Only a NEW output directory; never mutate the source/current/installed app.
    destination = new_output(output, source)
    reserve_staging(source, destination, archive=submit)
    verify(source)
    destination.mkdir(parents=True, exist_ok=False)
    staged = destination / "visualizer.app"
    run("ditto", source, staged)
    verify(staged)
    receipt = {"source": str(source), "app": str(staged), "status": "not submitted",
               "team": config()[1], "identity": config()[0]}
    receipt_path = destination / "notarization.json"
    receipt_path.write_text(json.dumps(receipt, indent=2) + "\n")
    if not submit:
        print(f"NOT SUBMITTED; unchanged signed app staged at {staged}")
        return
    archive = destination / "notary-upload.zip"
    run("ditto", "-c", "-k", "--keepParent", staged, archive)
    finish_submission(staged, archive, profile, receipt, receipt_path, verify, 'execute')


def finish_submission(staged, upload, profile, receipt, receipt_path, verifier, assessment):
    # Record uncertainty BEFORE upload: a failed command/JSON decode must never
    # leave an apparently final success (or a misleading 'not submitted') receipt.
    receipt['status'] = 'submission unverified'
    receipt_path.write_text(json.dumps(receipt, indent=2) + '\n')
    # Authentication uses ONLY the explicitly selected, already configured profile.
    result = json.loads(run("xcrun", "notarytool", "submit", upload, "--keychain-profile", profile,
                            "--wait", "--output-format", "json"))
    receipt.update(submission=result)
    receipt_path.write_text(json.dumps(receipt, indent=2) + "\n")
    if not isinstance(result, dict):
        raise ValueError("notary submission must return a JSON object")
    request_id = result.get("id")
    if not isinstance(request_id, str) or not re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", request_id):
        raise ValueError("notary submission returned no valid request id")
    if result.get("status") != "Accepted":
        raise ValueError("notary submission not Accepted; no stapling performed")
    info = json.loads(run("xcrun", "notarytool", "info", request_id, "--keychain-profile", profile,
                          "--output-format", "json"))
    if not isinstance(info, dict) or info.get("id") != request_id or info.get("status") != "Accepted":
        raise ValueError("notary info did not confirm the exact Accepted submission")
    receipt.update(status="Accepted; stapling unverified", confirmation=info)
    receipt_path.write_text(json.dumps(receipt, indent=2) + "\n")
    run("xcrun", "stapler", "staple", staged)
    run("xcrun", "stapler", "validate", staged)
    verifier(staged)
    context = ('--context', 'context:primary-signature') if assessment == 'open' else ()
    run("spctl", "--assess", "--type", assessment, *context, "--verbose=4", staged)
    receipt["status"] = "Accepted; staple validated; Gatekeeper assessment passed"
    receipt_path.write_text(json.dumps(receipt, indent=2) + "\n")
    print(f"Accepted and stapled (NOT installed/published): {staged}")


def verify_dmg(dmg):
    identity, team = config()
    requirement = ("=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
                   f" and certificate leaf[subject.OU] = {json.dumps(team)}"
                   f" and certificate leaf[subject.CN] = {json.dumps(identity)}")
    run('codesign', '--verify', '--strict', '-R', requirement, dmg)
    # DMGs are signed data containers, not universal executables: no arch/runtime
    # flags or executable entitlements. Still require exact signer/team/timestamp.
    details = subprocess.run(['codesign', '-d', '--verbose=4', str(dmg)], check=True, capture_output=True)
    text = (details.stdout + details.stderr).decode()
    authorities = re.findall(r'^Authority=(.+)$', text, re.M)
    teams = re.findall(r'^TeamIdentifier=(.+)$', text, re.M)
    timestamps = re.findall(r'^Timestamp=(.+)$', text, re.M)
    if (len(authorities) < 2 or authorities[0] != identity or teams != [team] or 'Signature=adhoc' in text):
        raise ValueError(f'wrong Developer ID signer/team: {dmg}')
    if len(timestamps) != 1 or timestamps[0].strip().lower() in ('', 'none', 'not set'):
        raise ValueError(f'secure timestamp missing: {dmg}')


def notarize_dmg(dmg, output, submit=False, profile=None):
    identity, team = config()
    submission_options(submit, profile)
    source = Path(dmg).resolve(strict=True)
    if not source.is_file() or source.suffix.casefold() != '.dmg':
        raise ValueError('requires an already packaged .dmg file')
    destination = new_output(output, source)
    reserve_staging(source, destination)
    destination.mkdir(parents=True, exist_ok=False)
    staged = destination / source.name
    run('ditto', source, staged)
    run('hdiutil', 'verify', staged)
    receipt = {'source': str(source), 'dmg': str(staged), 'status': 'not submitted',
               'team': team, 'identity': identity,
               'scope': 'DMG container only; no claim about the contained app ticket'}
    receipt_path = destination / 'notarization.json'
    receipt_path.write_text(json.dumps(receipt, indent=2) + '\n')
    if not submit:
        print(f'NOT SUBMITTED; unchanged DMG staged (not signed by this invocation) at {staged}')
        return
    receipt['status'] = 'signing unverified; not submitted'
    receipt_path.write_text(json.dumps(receipt, indent=2) + '\n')
    run('codesign', '--force', '--sign', identity, '--timestamp', staged)
    verify_dmg(staged)
    finish_submission(staged, staged, profile, receipt, receipt_path, verify_dmg, 'open')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("config")
    output_check = sub.add_parser("new-output")
    output_check.add_argument("output", type=Path)
    check = sub.add_parser("verify")
    check.add_argument("app", type=Path)
    for command, source in (('notarize', 'app'), ('notarize-dmg', 'dmg')):
        notary = sub.add_parser(command)
        notary.add_argument(source, type=Path)
        notary.add_argument("--output", type=Path, required=True)
        notary.add_argument("--submit", action="store_true", default=False)
        notary.add_argument("--keychain-profile")
    args = parser.parse_args()
    try:
        if args.command == "config":
            config()
        elif args.command == "new-output":
            config()
            print(new_output(args.output))
        elif args.command == "verify":
            verify(args.app)
        elif args.command == 'notarize-dmg':
            notarize_dmg(args.dmg, args.output, args.submit, args.keychain_profile)
        else:
            notarize(args.app, args.output, args.submit, args.keychain_profile)
    except (ValueError, OSError, Refused, subprocess.CalledProcessError, plistlib.InvalidFileException) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
