#!/bin/bash
# Phase 1 release verification — checks one exact .app (and optionally one exact
# .dmg) against the sealed Phase 1 release contract. Read-only: it never edits,
# re-signs, installs, launches the app or publishes anything. It runs the
# bundled CLI's help and unavailable-status smoke checks.
#
# Usage:
#   bash scripts/verify-release.sh /path/to/visualizer.app [/path/to/Visualizer.dmg]
#
# Optional: --report /path/outside/repo/verification.txt   (default: beside the app)
#           --privacy-scan     (run scripts/scan_release_privacy.py over the bundle)
#           --require-notarized (Developer ID, stapled app ticket + Gatekeeper)
#
# Signer: verify with the same VISUALIZER_SIGN_IDENTITY the build used (unset =
# ad-hoc). A publisher build verified without it fails the signer check.
#
# Every check prints PASS/FAIL; the script exits 1 if any check failed.
set -uo pipefail

# Located through `${BASH_SOURCE[0]}` rather than `$0` so the parsing gates
# below can also be sourced in isolation (see the test hook further down).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
. "$SCRIPT_DIR/release-identity.sh"

# ---------------------------------------------------------- testable parts ---
# `otool -L` prints a header line PER ARCHITECTURE for a universal binary
# (`<path> (architecture <arch>):`) and a single plain `<path>:` header for a
# thin one. Every one of those headers is discarded here — the first line
# always, then each remaining per-architecture header. Anything the filter does
# not recognise is kept as a dependency and must satisfy the allowlist, so an
# unexpected `otool` shape fails the gate rather than silently passing it.
dylib_inventory() {
  otool -L "$1" 2>/dev/null | awk '
    NR == 1 { next }
    /\(architecture [^)]*\):[[:space:]]*$/ { next }
    NF { print $1 }
  '
}

# Reads a `dylib_inventory` listing on stdin. Only the OS locations are system
# libraries: a bundled `@loader_path`/`@executable_path` dependency or any other
# non-system path is reported.
non_system_dylibs() {
  grep -v '^/usr/lib/' | grep -v '^/System/Library/' | grep -v '^@rpath/' || true
}

# Dynamic-library gate for one executable. Status 0 = the inventory is readable
# and every dependency of every architecture is a system library; status 2 =
# nothing could be read (fail closed, never a silent pass); status 1 = non-system
# dependencies. Prints the detail the caller reports.
dylib_gate() {
  local inventory non_system
  inventory="$(dylib_inventory "$1")"
  [ -n "$inventory" ] || return 2
  non_system="$(non_system_dylibs <<< "$inventory")"
  if [ -z "$non_system" ]; then
    printf '%s entries, every architecture' "$(wc -l <<< "$inventory" | tr -d ' ')"
    return 0
  fi
  printf 'non-system libraries: %s' "$(tr '\n' ' ' <<< "$non_system")"
  return 1
}

# Signature-directory gate for one packaged bundle. Signing a bundle (ad-hoc
# `codesign --force --sign -` or the self-signed publisher identity) writes
# Contents/_CodeSignature/CodeResources — the exact file
# `codesign --verify --deep --strict` reads — so that member is required, not
# stray. Status 0 = exactly that member; status 1 = missing or not
# a regular file; status 2 = further members, printed for the caller.
signature_directory_gate() {
  local dir="$1/Contents/_CodeSignature" stray
  [ -f "$dir/CodeResources" ] || return 1
  stray="$(find "$dir" -mindepth 1 -print | grep -v -F -x "$dir/CodeResources" || true)"
  [ -z "$stray" ] && return 0
  printf '%s' "$(tr '\n' ' ' <<< "$stray")"
  return 2
}

# Signer gate over `codesign -dv --verbose=4` output. With the default "-" the
# signature must be ad-hoc (no certificate). With a named identity it must be
# that one self-signed certificate: a single Authority equal to the name — so
# no Apple chain, no Developer ID. Status 0 = matches; 1 = mismatch, reason
# printed. Pure, for fixtures in test_verify_release_parsing.py.
signature_identity_gate() {
  local details="$1" expected="$2" authorities count
  authorities="$(sed -n 's/^Authority=//p' <<< "$details")"
  if [ "$expected" = "-" ]; then
    if grep -q '^Signature=adhoc$' <<< "$details" && [ -z "$authorities" ]; then
      return 0
    fi
    printf 'expected an ad-hoc signature, found authority [%s]' "$(tr '\n' ';' <<< "$authorities")"
    return 1
  fi
  if grep -q '^Signature=adhoc' <<< "$details"; then
    printf 'ad-hoc signature, expected the identity "%s"' "$expected"
    return 1
  fi
  count="$(grep -c . <<< "$authorities")"
  if [ "$count" != "1" ] || [ "$authorities" != "$expected" ]; then
    printf 'signed by [%s], expected exactly the self-signed "%s"' "$(tr '\n' ';' <<< "$authorities")" "$expected"
    return 1
  fi
  return 0
}

# Require a real executable of exactly the shipping architectures. Kept pure
# for synthetic bundle and lipo fixtures in test_verify_release_parsing.py.
cli_bundle_gate() {
  local cli="$1/Contents/Resources/visualizer-api" actual required
  [ -f "$cli" ] && [ ! -L "$cli" ] && [ -x "$cli" ] || return 1
  actual="$(lipo -archs "$cli" 2>/dev/null | tr ' ' '\n' | sort | xargs)"
  required="$(printf '%s' "$VISUALIZER_REQUIRED_ARCHS" | tr ' ' '\n' | sort | xargs)"
  [ "$actual" = "$required" ]
}

# Test hook, deliberately above every executing statement: sourcing this file
# defines the gates above and runs none of the verification.
# scripts/tests/test_verify_release_parsing.py exercises them there. Executing
# it, as every release flow does, is unaffected.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi

APP=""
DMG=""
REPORT=""
PRIVACY_SCAN=1
REQUIRE_NOTARIZED=0
FAILED=0

while [ $# -gt 0 ]; do
  case "$1" in
    --report) REPORT="${2:-}"; shift 2 ;;
    --privacy-scan) PRIVACY_SCAN=1; shift ;;
    --no-privacy-scan) PRIVACY_SCAN=0; shift ;;
    --require-notarized) REQUIRE_NOTARIZED=1; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *)
      if [ -z "$APP" ]; then APP="$1"
      elif [ -z "$DMG" ]; then DMG="$1"
      else printf 'unknown argument: %s\n' "$1" >&2; exit 64
      fi
      shift ;;
  esac
done

[ -n "$APP" ] || { printf 'usage: verify-release.sh <app> [dmg] [--report FILE] [--privacy-scan]\n' >&2; exit 64; }
[ -d "$APP" ] || { printf 'FAIL: app not found: %s\n' "$APP" >&2; exit 1; }
case "$APP" in "$REPO_ROOT"/*) printf 'FAIL: refusing to verify a bundle inside the tracked repository\n' >&2; exit 64 ;; esac

[ -n "$REPORT" ] || REPORT="$(dirname "$APP")/verification.txt"
case "$REPORT" in "$REPO_ROOT"/*) printf 'FAIL: report must live outside the tracked repository\n' >&2; exit 64 ;; esac

EXE="$APP/Contents/MacOS/$VISUALIZER_EXECUTABLE_NAME"
ENTITLEMENTS_PLIST="$(dirname "$REPORT")/candidate-entitlements.plist"

pass() { printf 'PASS  %s\n' "$1" | tee -a "$REPORT"; }
fail() { printf 'FAIL  %s\n' "$1" | tee -a "$REPORT" >&2; FAILED=1; }
check() { if [ "$1" = "$2" ]; then pass "$3 = $2"; else fail "$3: expected '$2', got '$1'"; fi; }

: > "$REPORT"
printf '== Visualizer Phase 1 release verification ==\n' | tee -a "$REPORT"
printf 'app: %s\nreport: %s\n' "$APP" "$REPORT" | tee -a "$REPORT"

# ---------------------------------------------------------------- identity ---
check "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist" 2>/dev/null)" "$VISUALIZER_BUNDLE_ID" "CFBundleIdentifier"
check "$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist" 2>/dev/null)" "$VISUALIZER_MARKETING_VERSION" "CFBundleShortVersionString"
check "$(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist" 2>/dev/null)" "$VISUALIZER_BUILD_VERSION" "CFBundleVersion"
check "$(plutil -extract LSMinimumSystemVersion raw "$APP/Contents/Info.plist" 2>/dev/null)" "$VISUALIZER_MIN_MACOS" "LSMinimumSystemVersion"
check "$(plutil -extract LSUIElement raw "$APP/Contents/Info.plist" 2>/dev/null)" "true" "LSUIElement (menu-bar app, no Dock icon)"
[ -x "$EXE" ] || fail "executable missing: $EXE"

# -------------------------------------------------------------- structures ---
if [ -e "$APP/Contents/PlugIns" ]; then fail "PlugIns present — parked widget must not be embedded"; else pass "no PlugIns directory"; fi
if [ -e "$APP/Contents/embedded.provisionprofile" ]; then fail "provisioning profile present"; else pass "no embedded.provisionprofile"; fi
if [ -d "$APP/Contents/Frameworks" ]; then fail "Contents/Frameworks present — unexpected non-system framework"; else pass "no Contents/Frameworks"; fi
APPEXES="$(find "$APP/Contents" -name '*.appex' -print 2>/dev/null || true)"
if [ -n "$APPEXES" ]; then
  fail "app extension(s) present: $(tr '\n' ' ' <<< "$APPEXES")"
else
  pass "no .appex anywhere in the bundle"
fi

# ------------------------------------------------------------ architectures ---
if [ -x "$EXE" ]; then
  ARCHS="$(lipo -archs "$EXE" 2>/dev/null | tr -s ' ' | sed 's/^ //;s/ $//')"
  SORTED_ARCHS="$(tr ' ' '\n' <<< "$ARCHS" | sort | tr '\n' ' ' | sed 's/ *$//')"
  REQUIRED_SORTED="$(tr ' ' '\n' <<< "$VISUALIZER_REQUIRED_ARCHS" | sort | tr '\n' ' ' | sed 's/ *$//')"
  if [ "$SORTED_ARCHS" = "$REQUIRED_SORTED" ]; then
    pass "executable architectures: $ARCHS"
  else
    fail "executable architectures: expected '$VISUALIZER_REQUIRED_ARCHS' (any order), got '$ARCHS'"
  fi
fi

if cli_bundle_gate "$APP"; then
  pass "bundled visualizer-api executable and architectures"
  CLI="$APP/Contents/Resources/visualizer-api"
  if "$CLI" --help > /dev/null 2>&1; then pass "CLI help smoke"; else fail "CLI help smoke"; fi
  # A socket path in a fresh private directory that nothing listens on: this
  # exercises the status transport without contacting the user's running app
  # or data (the HTTP --port flag is retired, Refs #212).
  CLI_SOCKET_DIR="$(mktemp -d "${TMPDIR:-/tmp}/visualizer-cli-smoke.XXXXXX")"
  CLI_STATUS="$("$CLI" status --socket "$CLI_SOCKET_DIR/none.sock" 2>&1)"; CLI_EXIT=$?
  rmdir "$CLI_SOCKET_DIR" 2>/dev/null
  if [ "$CLI_EXIT" -eq 3 ] && [[ "$CLI_STATUS" == *"is not running"* ]]; then
    pass "CLI status unavailable smoke"
  else
    fail "CLI status unavailable smoke (expected exit 3 / \"is not running\")"
  fi
else
  fail "bundled visualizer-api missing, non-executable, symlinked or wrong architecture"
fi

# --------------------------------------------------------------- notices ---
for name in LICENSE THIRD-PARTY-NOTICES.md; do
  src="$REPO_ROOT/$name"
  dst="$APP/Contents/Resources/$name"
  if [ ! -f "$dst" ]; then
    fail "$name missing from app bundle Resources"
  elif ! cmp -s "$src" "$dst"; then
    fail "$name in the bundle differs from the source copy"
  else
    pass "$name present in bundle and byte-identical to source"
  fi
done

# ------------------------------------------- vendored asset byte-equality ---
declare -a VENDORED=(
  "visualizer/visualizer/BlobWorldWeb/vendor/phaser-3.80.1.min.js"
  "visualizer/visualizer/BlobWorldWeb/vendor/phaser-LICENSE.md"
  "visualizer/visualizer/BlobWorldWeb/vendor/PressStart2P-Regular.ttf"
  "visualizer/visualizer/BlobWorldWeb/vendor/PressStart2P-OFL.txt"
)
for rel in "${VENDORED[@]}"; do
  base="$(basename "$rel")"
  found="$(find "$APP/Contents/Resources" -name "$base" -type f | head -1)"
  if [ -z "$found" ]; then
    fail "bundled asset missing: $base"
  elif ! cmp -s "$REPO_ROOT/$rel" "$found"; then
    fail "bundled asset differs from source: $base"
  else
    pass "bundled asset byte-identical: $base"
  fi
done
PHASER_SHA="$(shasum -a 256 "$REPO_ROOT/visualizer/visualizer/BlobWorldWeb/vendor/phaser-3.80.1.min.js" | awk '{print $1}')"
check "$PHASER_SHA" "62081f6a1b51d040473f919ffedef9009953c20833518e146da5a8d1c9405ea8" "vendored Phaser 3.80.1 SHA-256"
FONT_SHA="$(shasum -a 256 "$REPO_ROOT/visualizer/visualizer/BlobWorldWeb/vendor/PressStart2P-Regular.ttf" | awk '{print $1}')"
check "$FONT_SHA" "7b939b816f8ce185dd8c2c59e85fb05d3dcd5cde0c0b0de4a1651cb5af9c2c2b" "vendored Press Start 2P SHA-256"

# ------------------------------------------------------------------- icon ---
if [ -f "$APP/Contents/Resources/AppIcon.icns" ] || [ -f "$APP/Contents/Resources/Assets.car" ]; then
  pass "compiled app icon resources present"
else
  fail "no compiled app icon resource (AppIcon.icns/Assets.car) in the bundle"
fi
bash "$SCRIPT_DIR/verify_app_icon.sh" >/dev/null 2>&1 \
  && pass "source app icon is the approved original artwork" \
  || fail "source app icon gate failed — see scripts/verify_app_icon.sh"

# The bundled notices must be byte-identical to the root copies: a duplicated file
# that can drift is a redistribution risk, so the candidate proves they match.
for pair in "LICENSE:LICENSE" "THIRD-PARTY-NOTICES.md:THIRD-PARTY-NOTICES.md"; do
  root="${pair%%:*}"; bundled="${pair##*:}"
  if [ -f "$REPO_ROOT/$root" ] && [ -f "$APP/Contents/Resources/$bundled" ]; then
    if cmp -s "$REPO_ROOT/$root" "$APP/Contents/Resources/$bundled"; then
      pass "bundled $bundled is byte-identical to the root copy"
    else
      fail "bundled $bundled differs from the root copy — the notices have drifted"
    fi
  fi
done
for vendored in phaser-LICENSE.md PressStart2P-OFL.txt; do
  [ -f "$APP/Contents/Resources/BlobWorldWeb/vendor/$vendored" ] \
    && pass "bundled BlobWorldWeb vendor notice present: $vendored" \
    || fail "bundled BlobWorldWeb vendor notice missing: $vendored"
done

# -------------------------------------------------------------------- ATS ---
ATS_ARBITRARY="$(plutil -extract NSAppTransportSecurity.NSAllowsArbitraryLoads raw "$APP/Contents/Info.plist" 2>/dev/null)"
check "$ATS_ARBITRARY" "true" "ATS NSAllowsArbitraryLoads (owner-accepted plaintext loopback/Tailscale posture)"
ATS_KEYS="$(plutil -extract NSAppTransportSecurity xml1 -o - "$APP/Contents/Info.plist" 2>/dev/null | grep -c '<key>')"
check "$ATS_KEYS" "1" "exactly one ATS key"

# -------------------------------------------------------------- signature ---
if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
  pass "codesign --verify --deep --strict"
else
  fail "codesign --verify --deep --strict"
fi
if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
  python3 "$VISUALIZER_APPLE_HELPER" verify "$APP" \
    && pass "Developer ID app/CLI signer, Apple trust, team, runtime, timestamp and empty entitlements (both architectures)" \
    || fail "Developer ID app/CLI verification"
else
TEAM="$(codesign -dv --verbose=4 "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -1)"
if [ -z "$TEAM" ] || [ "$TEAM" = "not set" ]; then
  pass "no Apple Team Identifier (not Developer ID)"
else
  fail "candidate carries an Apple Team Identifier ($TEAM) — this release has no Apple team"
fi
# The app and its bundled CLI must both carry the expected signer: ad-hoc by
# default, or the self-signed identity named by VISUALIZER_SIGN_IDENTITY.
for signed in "$APP" "$APP/Contents/Resources/visualizer-api"; do
  SIGNER_REASON="$(signature_identity_gate "$(codesign -dv --verbose=4 "$signed" 2>&1)" "$VISUALIZER_SIGN_IDENTITY")"
  if [ $? -eq 0 ]; then
    pass "$(basename "$signed") is $VISUALIZER_SIGNING_LABEL"
  else
    fail "$(basename "$signed") signer: $SIGNER_REASON"
  fi
done
fi

# Entitlements are fail-closed: an unreadable or unparseable entitlement set is a
# failed gate, never a silent pass. An honestly empty set is allowed and recorded.
ENT_READ=0
codesign -d --entitlements :- "$APP" > "$ENTITLEMENTS_PLIST" 2>/dev/null && ENT_READ=1
if [ "$ENT_READ" -ne 1 ]; then
  fail "could not read the candidate's signed entitlements — the entitlement gate cannot be satisfied"
elif [ ! -s "$ENTITLEMENTS_PLIST" ]; then
  pass "candidate carries no signed entitlements (empty set recorded: $ENTITLEMENTS_PLIST)"
elif ! plutil -p "$ENTITLEMENTS_PLIST" >/dev/null 2>&1; then
  fail "the candidate's signed entitlements are unparseable — refusing to report them as checked"
else
  pass "candidate entitlements saved and parse: $ENTITLEMENTS_PLIST"
  if grep -q "$VISUALIZER_FORBIDDEN_ENTITLEMENT" "$ENTITLEMENTS_PLIST"; then
    fail "signed entitlements contain $VISUALIZER_FORBIDDEN_ENTITLEMENT"
  else
    pass "no App Group entitlement in the signed candidate"
  fi
  for forbidden in "com.apple.security.app-sandbox" "get-task-allow"; do
    if plutil -p "$ENTITLEMENTS_PLIST" | grep -q "$forbidden"; then
      fail "signed entitlements contain $forbidden"
    fi
  done
  pass "entitlements carry no sandbox or get-task-allow key"
fi

# ------------------------------------------------------------- Gatekeeper ---
SPCTL="$(spctl --assess --type execute --verbose=4 "$APP" 2>&1)"; SPCTL_EXIT=$?
if [ "$REQUIRE_NOTARIZED" -eq 1 ]; then
  if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ] && [ "$SPCTL_EXIT" -eq 0 ] && xcrun stapler validate "$APP" >/dev/null 2>&1; then
    pass "stapled app ticket validated and Gatekeeper assessment passed"
  else
    fail "--require-notarized needs Developer ID, valid stapled ticket and accepted Gatekeeper assessment"
  fi
elif [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
  pass "Gatekeeper recorded only; notarization NOT established by signature checks"
fi
if grep -qi 'rejected' <<< "$SPCTL"; then
  pass "Gatekeeper assessment rejected as expected for an unnotarized build (recorded, not a defect)"
else
  pass "Gatekeeper assessment output recorded: $(head -1 <<< "$SPCTL")"
fi
printf '      spctl: %s\n' "$(tr '\n' ' ' <<< "$SPCTL" | head -c 300)" | tee -a "$REPORT"

# -------------------------------------------- dynamic-library inventory ---
if [ -x "$EXE" ]; then
  DYLIBS="$(dylib_gate "$EXE")"; DYLIBS_STATUS=$?
  case "$DYLIBS_STATUS" in
    0) pass "executable links only system libraries ($DYLIBS)" ;;
    2) fail "could not read a dynamic-library inventory for $EXE — refusing to report it as checked" ;;
    *) fail "executable links $DYLIBS" ;;
  esac
fi

# --------------------------------------------------------- privacy scan ---
# The scan covers the WHOLE bundle (MacOS, Frameworks, Resources), not just
# Resources, and every reviewed false positive must be named in the checked-in
# allowlist — an allowlisted hit is not the same thing as an unexamined one.
if [ "$PRIVACY_SCAN" -eq 1 ] && [ -f "$SCRIPT_DIR/scan_release_privacy.py" ]; then
  PRIVACY_ALLOWLIST="$SCRIPT_DIR/release-privacy-allowlist.json"
  [ -f "$PRIVACY_ALLOWLIST" ] \
    || fail "scripts/release-privacy-allowlist.json is missing — the bundle scan has no reviewed record"
  PRIVACY_ARGS=()
  [ -f "$PRIVACY_ALLOWLIST" ] && PRIVACY_ARGS=(--allowlist "$PRIVACY_ALLOWLIST")
  if PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/scan_release_privacy.py" \
       --max-file-bytes 67108864 --fail-on-uninspectable \
       "${PRIVACY_ARGS[@]}" "$APP" > "$(dirname "$REPORT")/privacy-scan.txt" 2>&1; then
    pass "privacy/forbidden-field scan of the whole candidate bundle"
  else
    fail "privacy/forbidden-field scan of the whole candidate bundle — see privacy-scan.txt"
  fi
  tee -a "$REPORT" < "$(dirname "$REPORT")/privacy-scan.txt" >/dev/null
elif [ "$PRIVACY_SCAN" -eq 1 ]; then
  fail "--privacy-scan requested but scripts/scan_release_privacy.py is missing"
fi

# -------------------------------------------------------------------- DMG ---
if [ -n "$DMG" ]; then
  if [ ! -f "$DMG" ]; then
    fail "DMG not found: $DMG"
  else
    case "$(basename "$DMG")" in
      *signed*|*notarized*|*notarised*|*verified*) fail "DMG filename claims signing/notarization: $(basename "$DMG")" ;;
      *) pass "DMG filename avoids signed/notarized claims" ;;
    esac
    check "$(basename "$DMG")" "$VISUALIZER_DMG_NAME" "DMG name matches the DMG-CONVENTION form"
    if hdiutil verify "$DMG" >/dev/null 2>&1; then pass "hdiutil verify"; else fail "hdiutil verify"; fi
    MOUNT="$(mktemp -d "${TMPDIR:-/tmp}/visualizer-dmg.XXXXXX")"
    if hdiutil attach "$DMG" -mountpoint "$MOUNT" -nobrowse -readonly >/dev/null 2>&1; then
      pass "DMG mounts read-only"
      [ -d "$MOUNT/visualizer.app" ] && pass "DMG contains the application" || fail "DMG is missing visualizer.app"
      if [ -L "$MOUNT/Applications" ] && [ "$(readlink "$MOUNT/Applications")" = "/Applications" ]; then
        pass "DMG Applications symlink -> /Applications"
      else
        fail "DMG Applications symlink missing or wrong target"
      fi
      for name in LICENSE THIRD-PARTY-NOTICES.md INSTALL.txt phaser-LICENSE.md PressStart2P-OFL.txt; do
        [ -f "$MOUNT/$name" ] && pass "DMG contains $name" || fail "DMG is missing $name"
      done
      # Full member inventory: every path, mode, symlink target and digest.
      MEMBERS="$(dirname "$REPORT")/dmg-members.txt"
      (cd "$MOUNT" && find . -mindepth 1 -print0 | sort -z | xargs -0 ls -ld) > "$MEMBERS" 2>&1
      (cd "$MOUNT" && find . -mindepth 1 -type f -print0 | sort -z | xargs -0 shasum -a 256) >> "$MEMBERS" 2>&1
      printf 'DMG member inventory (%s entries): %s\n' "$(wc -l < "$MEMBERS" | tr -d ' ')" "$MEMBERS" | tee -a "$REPORT"
      EXTRA="$(cd "$MOUNT" && find . -mindepth 1 -maxdepth 1 -print | sort \
        | grep -v -E '^\./(visualizer\.app|Applications|LICENSE|THIRD-PARTY-NOTICES\.md|INSTALL\.txt|phaser-LICENSE\.md|PressStart2P-OFL\.txt)$' || true)"
      if [ -z "$EXTRA" ]; then
        pass "DMG carries no member beyond the packaging convention"
      else
        fail "DMG carries unexpected members: $(tr '\n' ' ' <<< "$EXTRA")"
      fi
      APP_IN_DMG="$MOUNT/visualizer.app"
      for nested in Contents/PlugIns Contents/embedded.provisionprofile; do
        [ ! -e "$APP_IN_DMG/$nested" ] \
          || fail "packaged app carries $nested"
      done
      pass "packaged app carries no PlugIns or provisioning profile"
      SIGNATURE_GATE="$(signature_directory_gate "$APP_IN_DMG")"; SIGNATURE_GATE_STATUS=$?
      case "$SIGNATURE_GATE_STATUS" in
        0) pass "packaged app signature directory carries exactly the required CodeSignature/CodeResources" ;;
        1) fail "packaged app is missing Contents/_CodeSignature/CodeResources — the signature verified above cannot be present in the DMG" ;;
        *) fail "packaged app signature directory carries unexpected members: $SIGNATURE_GATE" ;;
      esac
      COPY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/visualizer-dmg-copy.XXXXXX")"
      if ditto "$MOUNT/visualizer.app" "$COPY_DIR/visualizer.app" 2>/dev/null; then
        if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
          python3 "$VISUALIZER_APPLE_HELPER" verify "$COPY_DIR/visualizer.app" \
            && pass "Developer ID app/CLI copied out of DMG verified" \
            || fail "Developer ID app/CLI copied out of DMG verification"
          if [ "$REQUIRE_NOTARIZED" -eq 1 ]; then
            xcrun stapler validate "$COPY_DIR/visualizer.app" >/dev/null 2>&1 \
              && spctl --assess --type execute "$COPY_DIR/visualizer.app" >/dev/null 2>&1 \
              && pass "DMG app staple and Gatekeeper accepted" || fail "DMG app notarization proof"
          fi
        fi
        codesign --verify --deep --strict "$COPY_DIR/visualizer.app" >/dev/null 2>&1 \
          && pass "app copied out of the DMG re-verifies" \
          || fail "app copied out of the DMG does not re-verify"
        check "$(shasum -a 256 "$COPY_DIR/visualizer.app/Contents/MacOS/$VISUALIZER_EXECUTABLE_NAME" | awk '{print $1}')" \
              "$(shasum -a 256 "$EXE" | awk '{print $1}')" "DMG executable matches the verified app"
      else
        fail "could not copy the app out of the DMG"
      fi
      rm -rf "$COPY_DIR"
      hdiutil detach "$MOUNT" >/dev/null 2>&1 || true
    else
      fail "DMG did not mount read-only"
    fi
    rmdir "$MOUNT" 2>/dev/null || true
    printf 'DMG SHA-256: %s\n' "$(shasum -a 256 "$DMG" | awk '{print $1}')" | tee -a "$REPORT"
    printf 'DMG bytes:   %s\n' "$(stat -f%z "$DMG")" | tee -a "$REPORT"
  fi
fi

printf 'app executable SHA-256: %s\n' "$(shasum -a 256 "$EXE" | awk '{print $1}')" | tee -a "$REPORT"
printf 'signing state: %s\n' "$VISUALIZER_SIGNING_LABEL" | tee -a "$REPORT"
printf 'signer: %s\n' "$(visualizer_signer_of "$APP")" | tee -a "$REPORT"
if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
  if [ "$REQUIRE_NOTARIZED" -eq 1 ] && [ "$FAILED" -eq 0 ]; then
    printf 'notarization: app ticket validated and Gatekeeper accepted (DMG container not notarized here)\n' | tee -a "$REPORT"
  else
    printf 'notarization: NOT established; --require-notarized and every required gate must pass\n' | tee -a "$REPORT"
  fi
else
  printf 'notarization: not notarized (no Developer ID, no Apple verification, no stapled ticket)\n' | tee -a "$REPORT"
  printf 'expected Gatekeeper result: rejected until the user approves it once (right-click Open)\n' | tee -a "$REPORT"
fi
printf 'migration/rollback record: docs/MIGRATION-AND-ROLLBACK.md (fixtures are exercised by the Plan 13 suite)\n' | tee -a "$REPORT"

if [ "$FAILED" -ne 0 ]; then
  printf '\nRELEASE VERIFICATION FAILED — see %s\n' "$REPORT" >&2
  exit 1
fi
printf '\nRELEASE VERIFICATION PASSED — see %s\n' "$REPORT"
