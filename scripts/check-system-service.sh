#!/bin/sh
# A notarized bundle can still be rejected by nesessionmanager at activation.
set -eu
ext="${1:?path to the Cage Lite network extension}"
codesign --verify --strict "$ext"
service=$(plutil -extract NetworkExtension.NEMachServiceName raw "$ext/Contents/Info.plist")
group=$(codesign -d --entitlements - --xml "$ext" 2>/dev/null | plutil -extract 'com\.apple\.security\.application-groups.0' raw - 2>/dev/null) || group=
team=$(codesign -dvv "$ext" 2>&1 | sed -n 's/^TeamIdentifier=//p')
if [ -z "$team" ] || [ "$group" != "$team.com.testbird.cagelite" ] || [ "$service" != "$group.network" ]; then
    echo "扩展的通信服务名与签名中的 App 群组不匹配，macOS 无法启用。" >&2
    exit 1
fi
