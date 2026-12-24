# Build and release visualizer

For ordinary use, download the app and follow the [User Guide](USER_GUIDE.md). This page is for contributors producing and verifying a release.

## Release identity

`scripts/release-identity.sh` defines the current source identity:

| Item | Value |
| --- | --- |
| App | `visualizer.app` |
| Version/build | `1.5.38` |
| Bundle ID | `com.driptothebone.visualizer` |
| Minimum macOS | `14.0` |
| Architectures | `arm64 x86_64` |
| Signing | release app and DMG: Developer ID Application signed, notarized by Apple and stapled; contributor default: ad-hoc signed, unnotarized |
| DMG filename | `Visualizer-1.5.38-macOS-universal.dmg` |

No Developer ID certificate or notarization credentials are supplied with source. For download checks, see [Download and verify](AGENT-SETUP.md#1-download-and-verify).

### Signing identity

Local builds are ad-hoc signed unless you name an identity. Existing Keychain access is not guaranteed to survive updates: file-based items can retain a build-specific code-hash restriction. Test startup with an unreadable saved item; signing success alone is not runtime acceptance.

```sh
export VISUALIZER_SIGN_IDENTITY="Example Local Signing Certificate"
export VISUALIZER_SIGN_KEYCHAIN=/path/to/the/keychain/holding/it.keychain-db   # optional; omit if it is in your search list
```

In the default `local` mode, set the same variables for `build-release.sh` and `verify-release.sh`. The builder refuses to start if the identity is missing, signs without a network timestamp (`--timestamp=none`), and checks the signer it produced. The local verifier requires exactly that one self-signed signer on the app and the bundled CLI — or an ad-hoc signature when no identity is set — and fails on any Apple Team Identifier. Unlock the keychain first if it is locked. Automatic Keychain reads are non-interactive and fail closed when permission is needed. The User Guide describes manual approval in Keychain Access; no release script changes a password or an item access-control list. The widget target remains in source but is not embedded in the shipping app.

### Explicit Developer ID distribution (owner-operated)

Select the account/team and certificate deliberately. The owner must already have a usable **Developer ID Application** certificate and private key configured locally. No script creates credentials, chooses the first certificate, repairs a Keychain or falls back to ad-hoc/self-signed signing. The public team ID is not a secret. Use the full certificate common name (not a fingerprint or Developer ID Installer identity):

```sh
export VISUALIZER_DISTRIBUTION_MODE=developer-id
export VISUALIZER_TEAM_ID=ABCDE12345  # example only: replace with the chosen public team ID
export VISUALIZER_SIGN_IDENTITY="Developer ID Application: Example Publisher (ABCDE12345)"
```

Keep all three variables for build, package and verification. The same existing `build-release.sh` creates a NEW candidate with candidate-owned build caches (it does not mutate the shared local-mode caches), signs the app and CLI inside-out with `--timestamp --options runtime`, and verifies both universal slices. Checks require the exact leaf name/team, Apple's trust anchor and Developer ID Application certificate extension, hardened runtime, a secure timestamp and **empty signed entitlements** on app and CLI. No JIT, debugger, library-validation or sandbox exception is approved. Unknown modes, missing helper, missing/wrong identity/team and signing/check failures stop the operation. The ad-hoc/self-signed `local` defaults are unchanged; a Developer ID identity is refused in local mode rather than being mislabeled as self-signed. Signature verification is not notarization.

Notarization is a **separate invocation**, with **NO submission by default**. It copies an already Developer ID-signed app to a NEW output directory; it never re-signs or staples the input/current candidate. Outputs must have no symlink components and must be outside the source, repository, Applications directories and app bundles (case-insensitive checks). Do not point new outputs into protected managed artifacts. App and DMG staging use the portable `bounded_build.guard` on the nearest existing output ancestor **before writing**: logical source bytes rounded to blocks plus per-entry overhead and 64 MiB working headroom; app submission reserves three times the source estimate for app plus ZIP expansion/metadata. This enforces the existing 20 GiB free-space floor plus operation reserve, warns below 30 GiB, has no skip switch, and is a preflight rather than continuous monitoring. It is not permission to bypass a managed-build refusal. The owner must configure an existing notarytool Keychain profile under the deliberately selected Apple account/team outside this tooling; never put a password or private key in shell arguments, docs, logs or chat.

```sh
# Offline preparation only: verifies and stages a copy, no credentials or submission.
python3 scripts/apple_distribution.py notarize /path/to/signed/visualizer.app --output /path/to/new-preparation
# Separately approved network submission, using an existing explicitly selected profile.
python3 scripts/apple_distribution.py notarize /path/to/signed/visualizer.app --output /path/to/new-notary-candidate --submit --keychain-profile OWNER_SELECTED_PROFILE
```

Submission waits for an exact `Accepted` result, confirms the same request ID with `notarytool info`, then staples and validates the **staged app**, re-verifies its signature and requires Gatekeeper acceptance. Invalid, unreadable or incomplete results and staple/assessment failures stop without a success claim. `notarization.json` records the stage reached; it is not itself proof of acceptance. Failed outputs remain for owner reconciliation, with no automatic overwrite or cleanup. No account/profile is auto-selected. The profile's Apple account/team binding is an owner-confirmed prerequisite; this tool does not inspect saved credentials. The public signing team is checked independently on every app/CLI slice.

Package the returned **stapled app**, not its original input. INSTALL.txt distinguishes Developer ID signing from a validated app ticket. The DMG container is not signed, submitted or stapled by this path; it contains the stapled app. Verify the app and the app copied out of the exact DMG with:

```sh
bash scripts/verify-release.sh /path/to/new-notary-candidate/visualizer.app /path/to/Visualizer-1.5.38-macOS-universal.dmg --require-notarized
```

`--require-notarized` requires Developer ID mode, a valid stapled app ticket and successful Gatekeeper assessment, including the app copied out of the DMG. Without it, Developer ID checks record notarization as unestablished.

For public distribution, **sign, notarize and staple the DMG container as well** using the separate flow below on the already packaged DMG. Keep the same identity/team/mode. The default only stages an unchanged copy and verifies the disk image; it does **not sign**, access signing/notary credentials, or upload. Only the separately authorized `--submit` invocation signs its new copy with the selected Developer ID Application identity and a secure timestamp (no executable runtime options), verifies Apple's anchor/Developer ID leaf extension and exact name/team/timestamp, submits the DMG itself, confirms the exact `Accepted` request, staples/validates the DMG, re-verifies its signature and requires Gatekeeper **open** assessment with `context:primary-signature`.

```sh
# Preparation only; neither signing nor submission.
python3 scripts/apple_distribution.py notarize-dmg /path/to/Visualizer-1.5.38-macOS-universal.dmg --output /path/to/new-dmg-preparation
# Owner-approved signing and upload using an existing explicitly chosen profile.
python3 scripts/apple_distribution.py notarize-dmg /path/to/Visualizer-1.5.38-macOS-universal.dmg --output /path/to/new-dmg-notary-candidate --submit --keychain-profile OWNER_SELECTED_PROFILE
```

Distribute the returned staged DMG, not its unchanged input. This flow never mounts, changes, or asserts a stapled ticket for the contained app: complete the app flow and exact packaged-app verification above independently. Conversely, an app ticket never proves the DMG container is notarized. `package-dmg.sh` and its local defaults remain unchanged; it does not invoke this flow. Both submission flows require an explicit profile only with `--submit`, retain unsuccessful staged outputs without overwrite/cleanup, and report incomplete stages as unverified.

These instructions use release version/build `1.5.38`. Confirm that the source identity, Xcode version/build and package filename agree before building. Changing source identity does not update an installed copy. Offline stub tests prove distribution-tooling branches only, not real Apple acceptance, quarantine first-open behaviour, migration, installation or publication.

## Build and verify

Use [Build storage](BUILD-STORAGE.md) for routine background builds. A release packaging run is a separate explicit operation, with Xcode installed and enough disk space. Do not use it to bypass a blocked managed candidate.

For an ad-hoc test build follow the copy and verification steps in Build storage. Both builders use the same universal CLI build, symbol stripping and pre-signing privacy checks. Each executable must contain exactly arm64 and x86_64. A file the scanner cannot inspect, including any file over 64 MiB, stops signing. Check the scan report before reviewing any stale allowlist entries.

The release script requires a clean committed source tree and expects a storage guard. Set `VISUALIZER_STORAGE_GUARD` to your approved `storage_guard.py`. If your development machine has no such guard, the script documents `VISUALIZER_SKIP_STORAGE_GUARD=1` as an explicit exception; record why before using it.

```sh
bash scripts/build-release.sh --output "../.release-output/visualizer/builds"
bash scripts/verify-release.sh /path/to/candidate/visualizer.app
bash scripts/package-dmg.sh /path/to/candidate/visualizer.app /path/to/candidate
bash scripts/verify-release.sh /path/to/candidate/visualizer.app /path/to/candidate/Visualizer-1.5.38-macOS-universal.dmg
bash scripts/new-release-evidence.sh --candidate-id CANDIDATE_ID
```

Replace example paths with the candidate printed by the builder. Outputs must be outside the tracked source repository; existing candidates are not overwritten. The portable default release root is the repository sibling `../.release-output/visualizer`: evidence uses `evidence/`, and the installer uses `install/pending/`. Ignore `.release-output/` in any enclosing source checkout. Managed build runners can explicitly export `VISUALIZER_RELEASE_ROOT` to their managed ignored output root; explicit `VISUALIZER_EVIDENCE_ROOT`, `VISUALIZER_EVIDENCE_ROOT_DEFAULT` and `VISUALIZER_ROLLBACK_ROOT` overrides remain supported. No home `release.env` file is sourced. Keep one current verified artifact and one temporary candidate, not timestamped artifact/rollback collections; evidence scaffolding does not grant retention or cleanup authority. The release build bundles the `visualizer-api` command-line tool (arm64 and x86_64) in `Contents/Resources`. Before it signs anything, the builder runs the whole-bundle privacy scan with `scripts/release-privacy-allowlist.json` over the unsigned candidate and stops on any unreviewed hit or stale allowlist entry (an entry that no longer matches the build); remove a stale entry rather than working around it. The verifier checks identity, architectures, signature, entitlements, icon, notices, vendored assets, the bundled CLI (architectures, offline help and its not-running status) and privacy findings. DMG verification mounts read-only and verifies the copied-out app too.

Keep the candidate hash, logs, migration results and runtime evidence together outside the repository. Check both themes, first open, basic monitoring and any enabled optional workflows against the exact candidate. Check every entry in the [macOS approvals list](../README.md#approvals-macos-asks-you-for) against the actual signed build: source inspection cannot establish which system dialogs an existing installation will show. Include no-session/closed-window collection, a chosen tool folder, account separation/stale windows, chat reset, conversation-scoped agents, Projects/group splits and archived-profile history in candidate acceptance. A compile or headless fixture is not proof of those interactions.

## Public source export

Only tracked paths listed in `scripts/release-allowlist.txt` ship. The public `AGENTS.md` is a reviewed setup/contribution guide; private instructions, session notes and internal audit history stay excluded. Export a clean tree without private Git history.

After committing the reviewed source, run:

```sh
bash scripts/verify_fresh_snapshot.sh
bash scripts/verify_fresh_clone.sh
```

On a Mac, `bash scripts/verify_fresh_snapshot.sh --with-xcode` also builds both architectures of the app and CLI from the export. It runs the same stripping, architecture checks and bundle privacy scan as the builders. The temporary products are unsigned and removed even with `--keep`.

The snapshot gate builds/tests the allowlisted export; the clone gate catches files missing from Git. The exporter rejects private instructions and private documentation even under an allowed directory, and fails if any allowlisted path is missing. In a Git checkout the gate exports committed bytes; `--worktree` audits uncommitted candidate bytes and can never be used to publish. Without `.git` it validates the history-free source archive it is part of. A public source commit is one fresh commit without private history. Set `TIC_PRIVACY_DENYLIST` to an external private identity list for strict release scans. Never include that list in the export.

```sh
python3 scripts/scan_release_privacy.py --kind release-tree --strict   --require-history-free --fail-on-uninspectable --max-file-bytes 67108864   --max-findings-per-file 10000   --allowlist scripts/release-privacy-source-allowlist.json --json /path/to/export
```

Review every finding. Existing allowlist exceptions match exact bytes; do not suppress a whole rule merely to pass. Run the scanner self-test and fixture-dependent tests from the development checkout. Separately inspect Git metadata if preparing a public repository: `python3 scripts/scan_release_privacy.py --git-metadata --strict /path/to/public-repo` accepts only the author and committer identities listed, one `Name <GitHub no-reply address>` per line, in an external file (`--allowed-identities PATH`, `TIC_PUBLIC_GIT_IDENTITIES`, or `public-git-identities.txt` next to the denylist). A no-reply address alone is not enough. With `--strict`, a missing or empty list is an error. Keep the list out of the export.

## Install only with approval

Building and verifying do not authorize replacing the user's app. `install-release.sh` needs a receipt naming the exact executable SHA-256 and explicit install approval. It stages and verifies approved bytes and saves verified recovery before replacement. Only one pending transaction is allowed; another install is refused until explicit acceptance/closeout. Failed or interrupted transactions remain blocked for owner recovery/reconciliation, never silently deleted. Operations are serialized; an interrupted operation lock requires explicit owner reconciliation. `--dry-run` writes nothing: it checks the gate, paths, receipt hash and signature, but full release verification runs only on actual installation.

```sh
VISUALIZER_INSTALL_APPROVED=1 bash scripts/install-release.sh   --candidate /path/to/candidate/visualizer.app --approval /path/to/approval.md
```

After runtime acceptance of the exact installed bytes, explicitly close the pending transaction:

```sh
VISUALIZER_INSTALL_APPROVED=1 bash scripts/install-release.sh --finalize --approval /path/to/acceptance.md
```

Closeout verifies the installed signature, recorded approved executable hash and complete installed bundle inventory against the sealed accepted candidate (or restored app), checks the generated manifest and path/member safety, then moves only `install/pending/` to macOS Trash (no permanent-delete fallback). It refuses symlinks, unknown outputs, mismatched paths or changed bytes. It never cleans the whole release root, candidate source, live data or user backups. Failed pre-replacement transactions that cannot be finalized against accepted installed bytes need explicit owner reconciliation. There is no standing retained installer backup after acceptance.

Add `--launch` only when launch is approved. Check the installer destination before running it. See [MIGRATION-AND-ROLLBACK.md](MIGRATION-AND-ROLLBACK.md) for data backups and rollback.

Legacy `install.sh`, `scripts/build_app.sh` and `scripts/setup-peer-dashboard.sh` are not the normal release or dashboard setup path. They have side effects such as installation or export; do not run them merely to validate documentation.

No repository creation, no push, no tag or release publication occurs in the build/verify/package steps. Publishing requires separate authorization. GitHub Actions runs the full test suite on macOS for every push and pull request to `main` (`.github/workflows/ci.yml`); it tests source and does not build, sign or publish a release. The manual-only dashboard screenshot comparison (`.github/workflows/dashboard-screenshots.yml`, locally `bash scripts/dashboard_screenshots.sh`) checks how the web page looks, not a release candidate.
