#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 Scripts/check-release.py
./Scripts/build.sh Release

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Config/Info.plist)
APP='build/DerivedData/Build/Products/Release/Tauross.app'
# Xcode 27.2's lipo accepts a single architecture per verification.
for arch in arm64 x86_64; do
  lipo "$APP/Contents/MacOS/Tauross" -verify_arch "$arch"
  lipo "$APP/Contents/Helpers/TaurossLocation" -verify_arch "$arch"
  lipo "$APP/Contents/Helpers/TaurossIOSBridge" -verify_arch "$arch"
  lipo "$APP/Contents/Resources/Resources/Tools/adb" -verify_arch "$arch"
done
python3 Scripts/check-release.py --app "$APP"
mkdir -p dist
ZIP="Tauross-$VERSION-macos-universal.zip"
DMG="Tauross-$VERSION-macos-universal.dmg"
rm -f "dist/$ZIP" dist/appcast.xml
ditto -c -k --sequesterRsrc --keepParent "$APP" "dist/$ZIP"

STAGING=$(mktemp -d "${TMPDIR:-/tmp}/tauross-release.XXXXXX")
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP" "$STAGING/Tauross.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "Tauross $VERSION" -srcfolder "$STAGING" -ov -format UDZO "dist/$DMG"
hdiutil verify "dist/$DMG"
(
  cd dist
  shasum -a 256 "$ZIP" "$DMG" > SHA256SUMS.txt
)
echo "Release $VERSION packaged in dist/"
