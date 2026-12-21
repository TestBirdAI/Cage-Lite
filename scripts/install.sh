#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
src="${1:-build/Cage Lite.app}"
dest="/Applications/Cage Lite.app"
cmd="$HOME/.local/bin/cage-lite"
helper="$dest/Contents/Helpers/cagelite-core"
codesign --verify --deep --strict "$src"
test "$(plutil -extract CFBundleIdentifier raw "$src/Contents/Info.plist")" = com.testbird.cagelite
if [ -d "$src/Contents/Library/SystemExtensions" ]; then
    ./scripts/check-system-service.sh "$src/Contents/Library/SystemExtensions/com.testbird.cagelite.network.systemextension"
fi
if [ -d "$dest/Contents/Library/SystemExtensions" ] && [ ! -d "$src/Contents/Library/SystemExtensions" ]; then
    echo "安装目录含系统扩展，未用沙箱版覆盖。" >&2
    exit 1
fi
if [ -L "$cmd" ] || [ -e "$cmd" ]; then
    if [ "$(readlink "$cmd" || true)" != "$helper" ]; then
        echo "已有其他同名的命令 $cmd，未安装" >&2
        exit 1
    fi
fi
if [ -e "$dest" ] || [ -L "$dest" ]; then
    if [ -L "$dest" ] || [ "$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist")" != "com.testbird.cagelite" ]; then
        echo "同名应用已存在，未覆盖" >&2
        exit 1
    fi
    if ps -axo comm= | grep -Fq "$dest/Contents/"; then
        echo "请先退出已安装的 Cage Lite 及其会话" >&2
        exit 1
    fi
fi
mkdir -p "$HOME/.local/bin"
stage=$(mktemp -d "/Applications/.CageLite-install.XXXXXXXX")
trap 'if [ -d "$stage/previous.app" ] && [ ! -e "$dest" ]; then mv "$stage/previous.app" "$dest"; fi; rm -rf "$stage"' EXIT
ditto "$src" "$stage/Cage Lite.app"
codesign --verify --deep --strict "$stage/Cage Lite.app"
if [ -e "$dest" ]; then mv "$dest" "$stage/previous.app"; fi
mv "$stage/Cage Lite.app" "$dest"
if [ ! -L "$cmd" ]; then ln -s "$helper" "$cmd"; fi
printf 'Installed %s\nCLI %s\n' "$dest" "$cmd"
