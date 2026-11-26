#!/usr/bin/env bash
# Non-installing equivalent of install.sh's build/preparation stage.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/bounded_build.py guard
DERIVED="$PWD/.bounded-cache/xcode"
APP="$PWD/.bounded-output/visualizer.app"
[ ! -e "$APP" ] || { printf 'Refusing existing output: %s\n' "$APP" >&2; exit 1; }
xcodebuild -project visualizer/visualizer.xcodeproj -scheme visualizer \
  -destination 'generic/platform=macOS' -configuration Release \
  -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build
mkdir -p "$(dirname "$APP")"
ditto "$DERIVED/Build/Products/Release/visualizer.app" "$APP"
swift build --configuration release --product visualizer-api
CLI_BIN="$(swift build --configuration release --product visualizer-api --show-bin-path)/visualizer-api"
test -x "$CLI_BIN"
mkdir -p "$APP/Contents/Resources"
ditto "$CLI_BIN" "$APP/Contents/Resources/visualizer-api"
# Plan 13: the parked widget extension is excluded STRUCTURALLY — the app target
# no longer depends on visualizerWidgetExtension and no longer embeds it (see
# visualizer/visualizer.xcodeproj/project.pbxproj). A bundle that still contains
# an extension or a provisioning profile therefore means the project drifted, so
# this fails closed instead of silently stripping the evidence away.
if [ -e "$APP/Contents/PlugIns" ] || [ -n "$(find "$APP/Contents" -name '*.appex' -print -quit)" ]; then
  printf 'REFUSED: the built app still embeds an app extension: %s\n' "$APP" >&2
  exit 1
fi
if [ -e "$APP/Contents/embedded.provisionprofile" ]; then
  printf 'REFUSED: the built app carries a provisioning profile: %s\n' "$APP" >&2
  exit 1
fi
# Only this newly created candidate is touched; never the installed app.
rm -rf "$APP/Contents/_CodeSignature"
plutil -replace LSMinimumSystemVersion -string 14.0 "$APP/Contents/Info.plist"
# Remove linker/debug source paths from the new candidate before signing.
# Keep the Xcode cache/dSYM intact for symbolication.
xcrun strip -S "$APP/Contents/MacOS/visualizer"
xcrun strip -S "$APP/Contents/Resources/visualizer-api"
codesign --force --sign - "$APP/Contents/Resources/visualizer-api"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
printf 'Built only; not installed or published: %s\n' "$APP"
