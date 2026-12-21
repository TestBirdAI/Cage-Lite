#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
stage=$(mktemp -d "build/assemble.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Cage Lite.app"
helper="$app/Contents/Helpers/cagelite-core"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp LICENSE.Claude-Cage "$app/Contents/Resources/"
export MACOSX_DEPLOYMENT_TARGET=14.0
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
(cd core && CGO_ENABLED=1 go build -trimpath -o "../$helper" ./cmd/cagelite-core)
GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 xcrun swift build --package-path app -c release --jobs 2 --disable-automatic-resolution
for dep in SwiftTerm swift-png h; do
    cp "app/.build/checkouts/$dep/LICENSE" "$app/Contents/Resources/LICENSE.$dep"
done
bin="$(xcrun swift build --package-path app -c release --show-bin-path)"
# Remove SwiftPM's local source paths from the debug map before signing.
xcrun strip -S -o "$app/Contents/MacOS/CageLite" "$bin/CageLite"
xcrun swift scripts/icon.swift "$stage/CageLite.iconset"
iconutil -c icns -o "$app/Contents/Resources/CageLite.icns" "$stage/CageLite.iconset"
plutil -lint app/Info.plist
cp app/Info.plist "$app/Contents/Info.plist"
codesign --force --sign - --identifier com.testbird.cagelite.core "$helper"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
out="build/Cage Lite.app"
if [ -d "$out" ]; then mv "$out" "$stage/old.app"; fi
if ! mv "$app" "$out"; then
    if [ -d "$stage/old.app" ]; then mv "$stage/old.app" "$out"; fi
    exit 1
fi
printf 'Built %s\n' "$out"
