#!/bin/sh
# Run "make verify" first to assemble the SwiftPM executable and Go helper.
set -eu
cd "$(dirname "$0")/.."
mode=${1:-local}
arch=$(uname -m)
mkdir -p build/system
export MACOSX_DEPLOYMENT_TARGET=15.0
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
(cd core && CGO_ENABLED=1 go build -trimpath -buildmode=c-archive -o ../build/system/libCageLine.a ./cmd/cageline)
xcrun swiftc -target "$arch-apple-macos15.0" -import-objc-header system/Provider/CageLine.h \
    system/Provider/Policy.swift system/Provider/Providers.swift system/Tests/main.swift build/system/libCageLine.a \
    -framework Security -framework SystemConfiguration -framework CoreFoundation -lresolv -o build/system/check-policy
build/system/check-policy
set -- -project system/CageProtection.xcodeproj -scheme CageProtection -configuration Release ARCHS="$arch" ONLY_ACTIVE_ARCH=NO
case "$mode" in
    signed)
        : "${DEVELOPMENT_TEAM:?Provide the Apple developer team}"
        out="$PWD/build/DevSystem"
        set -- "$@" -destination 'platform=macOS,name=My Mac' "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM"
        if [ "${PROVISION:-0}" = 1 ]; then
            set -- "$@" -allowProvisioningUpdates
            if [ "${REGISTER_THIS_MAC:-0}" = 1 ]; then set -- "$@" -allowProvisioningDeviceRegistration; fi
        fi
        ;;
    local)
        out="$PWD/build/LocalSystem"
        set -- "$@" -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO
        ;;
    *) echo "Expected signed or local mode" >&2; exit 2 ;;
esac
# The Go archive is built outside the Xcode dependency graph. A clean build
# prevents relinking a prior version of the network policy.
xcodebuild "$@" -derivedDataPath "$out" clean build
app="$out/Build/Products/Release/Cage Lite.app"
ext="$app/Contents/Library/SystemExtensions/com.testbird.cagelite.network.systemextension"
test -x "$ext/Contents/MacOS/CageNetwork"
plutil -lint "$app/Contents/Info.plist" "$ext/Contents/Info.plist"
if [ "$mode" = signed ]; then
    for bundle in "$app" "$ext"; do
        codesign --verify --strict --deep "$bundle"
        test -f "$bundle/Contents/embedded.provisionprofile"
        codesign --display --entitlements - "$bundle" 2>/dev/null | grep -q 'app-proxy-provider-systemextension'
        codesign --display --entitlements - "$bundle" 2>/dev/null | grep -q 'content-filter-provider-systemextension'
    done
    ./scripts/check-system-service.sh "$ext"
    "$app/Contents/MacOS/CageLite" --self-test
fi
printf 'System build (%s): %s\n' "$mode" "$app"
