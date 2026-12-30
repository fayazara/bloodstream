#!/bin/zsh
# Makes dist/Bloodstream-<version>-arm64.zip, signed with a Developer ID and notarized by Apple.
#
# BLOODSTREAM_NOTARY  notarytool keychain profile, from `xcrun notarytool store-credentials` (required)
# BLOODSTREAM_SIGN    identity; the default is the first "Developer ID Application" one
# BLOODSTREAM_ID      bundle identifier; change it if you publish your own build
#
# Without a Developer ID, use build.sh or install.sh: they sign for this Mac only.
set -euo pipefail
cd "${0:A:h}/.."
profile=${BLOODSTREAM_NOTARY:?set it to a notarytool keychain profile}
sign=${BLOODSTREAM_SIGN:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)}
[[ -n $sign ]] || { print -u2 "No Developer ID Application certificate in the keychain."; exit 1; }
version=$(sed -n 's/^ *version: "\(.*\)",*/\1/p' package.blood)
name=Bloodstream-$version-arm64
app=dist/Bloodstream.app

BLOODSTREAM_SIGN=$sign BLOODSTREAM_ID=${BLOODSTREAM_ID:-com.fayazahmed.bloodstream} scripts/build.sh

ditto -c -k --norsrc --keepParent "$app" dist/notarize.zip
xcrun notarytool submit dist/notarize.zip --keychain-profile "$profile" --wait
rm dist/notarize.zip
# Fails if Apple did not accept it; `xcrun notarytool log <id>` says why.
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --strict "$app"
spctl -a -vvv -t exec "$app"

rm -rf "dist/$name" "dist/$name.zip"
mkdir "dist/$name"
mv "$app" "dist/$name/"
cp scripts/install.sh scripts/uninstall.sh LICENSE README.md "dist/$name/"
ditto -c -k --norsrc --keepParent "dist/$name" "dist/$name.zip"
shasum -a 256 "dist/$name.zip"
