#!/usr/bin/env bash
# Regenerates v7-release.visualizerbackup: a usage backup written by the
# v1.5.38 release's own Download code (usage ledger schema v7), from the
# synthetic usage in v7-release-writer.swift. UsageBackupV7ImportTests
# imports it into this build's ledger.
#
#   bash Tests/Fixtures/usage-backup/make-v7-release-backup.sh [release ref]
#
# Needs git and a Swift toolchain (set SWIFT to use another one). The release
# tree is built from a `git archive` in a private temporary folder; nothing in
# this checkout changes except the fixture file.
set -euo pipefail

ref="${1:-v1.5.38}"
here="$(cd "$(dirname "$0")" && pwd -P)"
repo="$(git -C "$here" rev-parse --show-toplevel)"
swift_bin="${SWIFT:-swift}"

umask 077
work="$(mktemp -d)"
# The backup code refuses symbolic links in its paths (macOS's temp folder
# is behind one), so work from the physical path.
work="$(cd "$work" && pwd -P)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/src" "$work/out" "$work/home"

git -C "$repo" archive "$ref" | tar -x -C "$work/src"
mkdir "$work/src/Sources/V7BackupFixtureWriter"
cp "$here/v7-release-writer.swift" "$work/src/Sources/V7BackupFixtureWriter/main.swift"
printf '%s\n' 'package.targets += [.executableTarget(name: "V7BackupFixtureWriter", dependencies: ["ClaudeVisualizerCore"], path: "Sources/V7BackupFixtureWriter")]' \
    >> "$work/src/Package.swift"

(cd "$work/src" && "$swift_bin" build --product V7BackupFixtureWriter)
bin="$(cd "$work/src" && "$swift_bin" build --show-bin-path)/V7BackupFixtureWriter"

HOME="$work/home" TZ=UTC "$bin" "$work/out/ledger" "$work/out/backup.visualizerbackup"
cp "$work/out/backup.visualizerbackup" "$here/v7-release.visualizerbackup"
chmod 644 "$here/v7-release.visualizerbackup"
echo "fixture: $(git -C "$repo" rev-parse "$ref^{commit}") -> v7-release.visualizerbackup"
