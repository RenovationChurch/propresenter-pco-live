#!/bin/bash
# Build PCOSync.app into build/. Needs Xcode or the Command Line Tools
# (xcode-select --install). No Apple developer account needed.
#
#   VERSION=1.2.0 scripts/build-app.sh   stamp a version (default: Info.plist's)
#   UNIVERSAL=1 scripts/build-app.sh     one app for Apple Silicon and Intel Macs
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v swift >/dev/null 2>&1; then
  echo "Swift not found. Install the Command Line Tools first:  xcode-select --install" >&2
  exit 1
fi

ARCH_ARGS=()
if [[ "${UNIVERSAL:-}" == 1 ]]; then ARCH_ARGS=(--arch arm64 --arch x86_64); fi

echo "==> Building (release)…"
swift build -c release --product PCOSync "${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}"
BIN="$(swift build -c release --show-bin-path "${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}")/PCOSync"

APP=build/PCOSync.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PCOSync"
cp macos/Info.plist "$APP/Contents/Info.plist"
if [[ -n "${VERSION:-}" ]]; then
  plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "${BUILD_NUMBER:-$VERSION}" "$APP/Contents/Info.plist"
fi
cp macos/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signature: enough for a locally built app to run and to register
# as a login item. Not notarized, so it's for this Mac (or ones you copy it to).
codesign --force --sign - "$APP"
echo "==> Built $APP ($(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist"); $(lipo -archs "$APP/Contents/MacOS/PCOSync"))"
