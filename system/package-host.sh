#!/bin/sh
set -eu
src="$SRCROOT/../build/Cage Lite.app/Contents"
target="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
mkdir -p "$target/Helpers" "$target/MacOS" "$target/Resources"
cp "$src/MacOS/CageLite" "$TARGET_BUILD_DIR/$EXECUTABLE_PATH"
cp "$src/Helpers/cagelite-core" "$target/Helpers/"
ditto "$src/Resources" "$target/Resources"
if [ "$CODE_SIGNING_ALLOWED" = YES ] && [ -n "$EXPANDED_CODE_SIGN_IDENTITY" ]; then
    /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime --timestamp=none --identifier com.testbird.cagelite.core "$target/Helpers/cagelite-core"
fi
