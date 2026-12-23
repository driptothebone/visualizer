#!/bin/bash
# Shared preparation for a fresh copy of an Xcode product. Both builders
# sign only after these checks pass. Keep the original binaries and dSYMs.

visualizer_prepare_executables() {
  local repo="$1" app="$2" scratch="$3" bin cli exe archs
  local swift_args=(build --package-path "$repo" --scratch-path "$scratch"
                    --configuration release --arch arm64 --arch x86_64)
  swift "${swift_args[@]}" --product visualizer-api
  bin="$(swift "${swift_args[@]}" --show-bin-path)"
  cli="$app/Contents/Resources/visualizer-api"
  if [ ! -f "$bin/visualizer-api" ] || [ ! -x "$bin/visualizer-api" ] ||
     [ -L "$bin/visualizer-api" ] || [ -L "$cli" ]; then
    echo "FAIL: expected a regular executable for visualizer-api" >&2
    return 1
  fi
  ditto "$bin/visualizer-api" "$cli"

  for exe in "$app/Contents/MacOS/visualizer" "$cli"; do
    if [ ! -f "$exe" ] || [ ! -x "$exe" ] || [ -L "$exe" ]; then
      printf 'FAIL: invalid bundle executable %s\n' "$exe" >&2
      return 1
    fi
    # -S alone leaves the Swift local symbol table in each slice. Together
    # the two tables pushed the app past the whole-file privacy scan limit.
    xcrun strip -S -x "$exe"
    archs="$(lipo -archs "$exe")"
    case "$archs" in
      'arm64 x86_64'|'x86_64 arm64') ;;
      *) printf 'FAIL: expected arm64 and x86_64 for %s, got %s\n' "$exe" "$archs" >&2; return 1 ;;
    esac
  done
  # strip can replace the file using the caller's umask.
  chmod 755 "$cli"
}

visualizer_scan_unsigned_bundle() {
  local scripts="$1" app="$2" report="$3" required
  local scanner="$scripts/scan_release_privacy.py" allowlist="$scripts/release-privacy-allowlist.json"
  for required in "$scanner" "$allowlist"; do
    if [ ! -f "$required" ]; then
      printf 'FAIL: %s is missing — the release privacy gate cannot run; not signing\n' "$required" >&2
      return 1
    fi
  done
  echo "==> privacy scan of the unsigned candidate bundle"
  if ! PYTHONDONTWRITEBYTECODE=1 python3 "$scanner" \
       --max-file-bytes 67108864 --fail-on-uninspectable \
       --allowlist "$allowlist" "$app" > "$report" 2>&1; then
    cat "$report" >&2
    printf 'FAIL: privacy scan of the unsigned candidate failed — not signing; see %s\n' "$report" >&2
    return 1
  fi
}
