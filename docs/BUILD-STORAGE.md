# Build without filling the disk

For a routine local build, select Xcode’s command-line tools and run these from the repository root:

```sh
python3 scripts/bounded_build.py status
python3 scripts/bounded_build.py plan
python3 scripts/bounded_build.py run
```

`run` builds and verifies an ad-hoc-signed app and prints its path. It does not install, open, publish or remove any app. It calls `scripts/build-only.sh` using `scripts/bounded-build.json`.

The app and bundled command-line tool both include Apple silicon and Intel code. The builder removes local and debug symbols from the copies in the bundle, checks both architectures and scans the unsigned bundle before signing. The original Xcode build and its dSYMs remain in the cache. A file larger than 64 MiB fails the scan.

To check a managed test build with the installer’s verifier, copy the app unchanged to a fresh directory outside the checkout. Run these commands from the checkout that owns the candidate with the default local signing settings.

```sh
stage="$(mktemp -d -t visualizer-verify)" &&
  ditto .bounded-output/visualizer.app "$stage/visualizer.app" &&
  bash scripts/verify-release.sh "$stage/visualizer.app" --privacy-scan
```

The report is beside the copy. Leave the managed candidate in place. Installation still requires the owner’s approval for that exact build.

## How it works

The manager fingerprints source, configuration, toolchain and declared inputs. Matching verified inputs can reuse an existing artifact. Changed inputs do not overwrite a protected candidate. Failed builds are not reusable verified artifacts.

`scripts/source-links.json` explicitly maps reviewed Swift fixture links to tracked, allowlisted canonical sources. Only their exact relative spelling is accepted; fingerprints include the mapping and target bytes. Public exports materialize these pairs as regular files from the selected revision (or current bytes in `--worktree` mode); history-free re-exports and materialized public Git checkouts require fixture/source byte equality. A public clone can therefore be fingerprinted and re-exported without recreating symlinks; mismatched copies fail closed. Without a manifest, links remain forbidden. Output, artifact and cleanup link refusals are unchanged. This Visualizer-local companion-helper change needs intentional reconciliation before updating other vendored build managers; it does not authorize changes to other repositories.

In a Git checkout, the tracked instruction links `CLAUDE.md` and `claw.md` point directly to `AGENTS.md`. The build checks their exact spelling and fingerprints the instructions. Only `AGENTS.md` enters the public source export.

Worktrees share a registry based on their common Git directory. New checkouts use `.visualizer-builds/`; existing registry locations are retained. Do not change HOME or use `--store` to bypass a retained candidate. Keep one current artifact and one candidate; do not import unknown old outputs into the registry.

The manager warns below 30 GiB free and refuses bulk work below 20 GiB, plus the configured operation reserve. Read the refusal instead of falling back to an unmanaged build.

## Accept, reject or clean

Inspect `status` and `plan` first. After the owner accepts or rejects the exact candidate:

```sh
python3 scripts/bounded_build.py accept --fingerprint EXACT_FINGERPRINT
# Or:
python3 scripts/bounded_build.py reject --fingerprint EXACT_FINGERPRINT
```

Acceptance is local artifact acceptance, not installation or publication. Rejection changes eligibility but does not delete files.

If a separately verified release has superseded a legacy registered current artifact, the owner may explicitly retire that registry copy:

```sh
python3 scripts/bounded_build.py retire-current --fingerprint EXACT_CURRENT_FINGERPRINT \
  --replacement /absolute/external/path/visualizer.app --replacement-sha256 EXACT_TREE_SHA256
```

Run from the current artifact's owning repository. The replacement hash is the manager's `inventory(Path(...))` tree digest (paths, modes and bytes), not the executable's SHA-256. The replacement must match the artifact basename/type, be outside source checkouts and the registry, and pass the configured verifier. The old artifact must be unchanged and inactive; the replacement may be running. Ambiguous candidate, pending, failed or superseded slots block retirement. This operation moves only the old registry copy to `superseded`; it never changes, installs or adopts the replacement, and deletes nothing. Preserve any required rollback or recoverable Trash copy before approving the resulting cleanup plan. Never edit registry JSON to bypass protection.

Cleanup needs approval of the exact generated plan:

```sh
python3 scripts/bounded_build.py plan
python3 scripts/bounded_build.py clean --approval EXACT_APPROVAL_SHA256
```

The cleaner checks hashes, ownership and active use. It refuses unknown paths, source, active artifacts and unsafe links. Do not delete installed apps, models, dirty worktrees or old artifacts to force a build through. Resolve interrupted or blocked registry state explicitly.

## Contributor checks

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/tests -p test_bounded_build.py -v
```

These tests use disposable repositories and small fake builders. They prove storage-manager behaviour, not a new app build. Packaging and installation are separate steps in [Release process](RELEASE-PROCESS.md).
