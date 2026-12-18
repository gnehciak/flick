#!/bin/bash
# Builds a universal Flick.app and packs it into build/Flick.dmg, with an
# Applications shortcut to drag it onto, and build/Flick.zip, which Flick's own
# updater downloads. A release without the zip updates nobody. Publish with:
#   gh release create v<version> build/Flick.dmg build/Flick.zip
set -euo pipefail
cd "$(dirname "$0")"

UNIVERSAL=1 ./build.sh
STAGE=build/dmg
rm -rf "$STAGE" build/Flick.dmg build/Flick.zip
mkdir -p "$STAGE"
ditto build/Flick.app "$STAGE/Flick.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname Flick -srcfolder "$STAGE" -ov -format UDZO build/Flick.dmg >/dev/null
rm -rf "$STAGE"
ditto -c -k --keepParent build/Flick.app build/Flick.zip
codesign --verify --deep --strict build/Flick.app
echo "Packed: build/Flick.dmg ($(du -h build/Flick.dmg | cut -f1)) and build/Flick.zip ($(du -h build/Flick.zip | cut -f1)), $(lipo -archs build/Flick.app/Contents/MacOS/Flick)"
