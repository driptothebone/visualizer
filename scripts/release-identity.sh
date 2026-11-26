#!/bin/bash
# Phase 1 release identity — the single source of truth every release script
# sources, and the exact tuple the Plan 13 regression suite pins against
# project.pbxproj and the public docs.
#
# Sourced, never executed:  . "$(dirname "$0")/release-identity.sh"
#
# Changing any value here is byte-bearing release work: the Xcode project, the
# docs, the receipt template output and this file must move together.

# Bundle + product identity
VISUALIZER_PRODUCT_NAME="Visualizer"
VISUALIZER_BUNDLE_ID="com.driptothebone.visualizer"
VISUALIZER_EXECUTABLE_NAME="visualizer"
VISUALIZER_WIDGET_BUNDLE_ID="com.driptothebone.visualizer.widget"

# Version/build (must equal MARKETING_VERSION / CURRENT_PROJECT_VERSION). From
# 1.2.0 on (owner, s125) the public version is a plain three-part number and is
# the ONLY number stated in README.md, USER_GUIDE.md and PRIVACY.md; the build
# number matches the marketing version so About displays one number.
# LaunchServices compares CFBundleVersion; preserve release ordering.
VISUALIZER_MARKETING_VERSION="1.5.38"
VISUALIZER_BUILD_VERSION="1.5.38"
VISUALIZER_VERSION_LABEL="1.5.38"

# Platform + architecture
VISUALIZER_MIN_MACOS="14.0"
VISUALIZER_REQUIRED_ARCHS="arm64 x86_64"

# Signing modes: local preserves the existing ad-hoc/self-signed behaviour.
# Developer ID is opt-in only; configured signing is never proof of notarization.
VISUALIZER_DISTRIBUTION_MODE="${VISUALIZER_DISTRIBUTION_MODE:-local}"
VISUALIZER_TEAM_ID="${VISUALIZER_TEAM_ID:-}"
case "$VISUALIZER_DISTRIBUTION_MODE" in
    local|developer-id) ;;
    *) printf 'FAIL: unknown VISUALIZER_DISTRIBUTION_MODE: %s\n' "$VISUALIZER_DISTRIBUTION_MODE" >&2; exit 64 ;;
esac
# Legacy local signing:
#   * Default ("-"): ad-hoc, for contributors who do not hold the publisher key.
#   * Public release: the self-signed publisher certificate below, chosen with
#       VISUALIZER_SIGN_IDENTITY="driptothebone Code Signing"
#     and, when that identity lives outside the default keychain search list,
#       VISUALIZER_SIGN_KEYCHAIN=/path/to/that.keychain-db   (passed to codesign --keychain)
#     A stable publisher signature identifies the publisher, but existing
#     Keychain items can still pin one build hash. Startup must tolerate denied
#     reads. This is NOT notarization; first-open approval is unchanged.
VISUALIZER_DEFAULT_SIGN_IDENTITY="-"
VISUALIZER_PUBLISHER_SIGN_IDENTITY="driptothebone Code Signing"
VISUALIZER_PUBLISHER_NAME="driptothebone"
VISUALIZER_SIGN_IDENTITY="${VISUALIZER_SIGN_IDENTITY:-$VISUALIZER_DEFAULT_SIGN_IDENTITY}"
VISUALIZER_SIGN_KEYCHAIN="${VISUALIZER_SIGN_KEYCHAIN:-}"
VISUALIZER_APPLE_HELPER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/apple_distribution.py"
if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
    # A missing helper or invalid/implicit identity/team terminates the caller.
    [ -f "$VISUALIZER_APPLE_HELPER" ] || { printf 'FAIL: missing apple_distribution.py\n' >&2; exit 1; }
    python3 "$VISUALIZER_APPLE_HELPER" config || exit 1
    VISUALIZER_SIGNING_LABEL="Developer ID signed; notarization not established"
elif [[ "$VISUALIZER_SIGN_IDENTITY" == 'Developer ID Application: '* ]]; then
    printf 'FAIL: Developer ID identities require explicit developer-id mode and public team ID\n' >&2
    exit 64
elif [ "$VISUALIZER_SIGN_IDENTITY" = "-" ]; then
    VISUALIZER_SIGNING_LABEL="ad-hoc signed, unnotarized"
elif [ "$VISUALIZER_SIGN_IDENTITY" = "$VISUALIZER_PUBLISHER_SIGN_IDENTITY" ]; then
    VISUALIZER_SIGNING_LABEL="signed by ${VISUALIZER_PUBLISHER_NAME} (self-signed), unnotarized"
else
    VISUALIZER_SIGNING_LABEL="signed by '${VISUALIZER_SIGN_IDENTITY}' (self-signed), unnotarized"
fi

# The codesign arguments every release script signs with. A self-signed
# identity gets --timestamp=none: there is no trusted timestamp authority for
# it, and signing must not make a network request.
visualizer_codesign_sign_args() {
    if [ "$VISUALIZER_DISTRIBUTION_MODE" = "developer-id" ]; then
        printf '%s\n' --sign "$VISUALIZER_SIGN_IDENTITY" --timestamp --options runtime
        if [ -n "$VISUALIZER_SIGN_KEYCHAIN" ]; then
            printf '%s\n' --keychain "$VISUALIZER_SIGN_KEYCHAIN"
        fi
        return 0
    fi
    if [ "$VISUALIZER_SIGN_IDENTITY" = "-" ]; then
        printf '%s\n' --sign -
        return 0
    fi
    printf '%s\n' --sign "$VISUALIZER_SIGN_IDENTITY" --timestamp=none
    if [ -n "$VISUALIZER_SIGN_KEYCHAIN" ]; then
        printf '%s\n' --keychain "$VISUALIZER_SIGN_KEYCHAIN"
    fi
}

# The signer a built bundle actually carries: "adhoc", the leaf certificate's
# common name, or "unsigned". Reads the bundle, not the settings above.
visualizer_signer_of() {
    local details authority
    details="$(codesign -dv --verbose=4 "$1" 2>&1)" || { printf 'unsigned\n'; return 0; }
    if grep -q '^Signature=adhoc' <<< "$details"; then
        printf 'adhoc\n'
        return 0
    fi
    authority="$(sed -n 's/^Authority=//p' <<< "$details" | head -1)"
    printf '%s\n' "${authority:-unsigned}"
}

# DMG naming convention (DMG-CONVENTION.md): no "signed"/"notarized" in names.
VISUALIZER_DMG_NAME="Visualizer-${VISUALIZER_MARKETING_VERSION}-macOS-universal.dmg"

# Project-managed generated storage, outside the tracked source tree. No home
# configuration is sourced. Fleet runners may explicitly export a managed root;
# per-purpose environment overrides remain supported. The sibling output folder
# must be ignored by any enclosing source checkout (see Release process).
VISUALIZER_RELEASE_ROOT="${VISUALIZER_RELEASE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.release-output/visualizer}"
VISUALIZER_EVIDENCE_ROOT_DEFAULT="${VISUALIZER_EVIDENCE_ROOT_DEFAULT:-$VISUALIZER_RELEASE_ROOT/evidence}"
VISUALIZER_ROLLBACK_ROOT_DEFAULT="$VISUALIZER_RELEASE_ROOT/install"

# The App Group the parked widget may carry; the shipping app must NEVER have it.
VISUALIZER_FORBIDDEN_ENTITLEMENT="com.apple.security.application-groups"
