#!/bin/sh
# Universal, Developer ID signed, notarized DMG in build/.
# Usage: NOTARY_PROFILE=<notarytool profile name> ./release.sh
set -e
cd "$(dirname "$0")"
fail() { echo "release.sh: $*" >&2; exit 1; }

id=$(security find-identity -v -p codesigning | awk '/"Developer ID Application: /{print $2; exit}')
[ -n "$id" ] || fail "no 'Developer ID Application' certificate found. Create it in your Apple Developer account, then retry."
[ -n "$NOTARY_PROFILE" ] || fail "NOTARY_PROFILE is not set. Create a profile with 'xcrun notarytool store-credentials <name>', then run NOTARY_PROFILE=<name> ./release.sh"

version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
app="build/dmg/ReviveScreen.app"
dmg="build/ReviveScreen-$version.dmg"
rm -rf build
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources"
cp AppIcon.icns "$app/Contents/Resources/"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$arch-apple-macos14.0" -import-objc-header bridge.h main.swift Settings.swift Touch.swift Auth.swift -o "build/$arch"
done
lipo -create build/arm64 build/x86_64 -output "$app/Contents/MacOS/ReviveScreen"
codesign --force --options runtime --timestamp --sign "$id" "$app"

ln -s /Applications build/dmg/Applications
hdiutil create -volname ReviveScreen -srcfolder build/dmg -format UDZO "$dmg"
codesign --force --timestamp --sign "$id" "$dmg"
xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$dmg" # fails if notarization was rejected
echo "release.sh: $dmg is ready"
