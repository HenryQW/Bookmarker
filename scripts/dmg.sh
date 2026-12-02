#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p build
ditto .build/Bookmarker.app "$STAGE/Bookmarker.app"
ln -s /Applications "$STAGE/Applications"
DMG="build/Bookmarker-${BUILD_VERSION:?}.dmg"
hdiutil create -fs HFS+ -format UDZO -volname Bookmarker -srcfolder "$STAGE" "$DMG" > /dev/null
codesign --sign "${SIGNING_IDENTITY:?}" "$DMG"
codesign --verify --strict "$DMG"
codesign -dvv "$DMG" 2>&1 | grep -x 'Authority=Bookmarker Self-Signed' > /dev/null
