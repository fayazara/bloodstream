#!/bin/zsh
# Builds and signs dist/Bloodstream.app. Needs Blood (https://github.com/anomalyco/blood) and Xcode's
# command line tools.
#
# macOS ties the two permissions to the signature. With a real identity they survive rebuilds; with the
# ad-hoc fallback they must be granted again after each one. BLOODSTREAM_SIGN picks an identity ("-" is
# ad hoc); the default is the first "Apple Development" one.
set -euo pipefail
export PATH="$HOME/.blood/bin:$PATH"
cd "${0:A:h}/.."
version=$(sed -n 's/^ *version: "\(.*\)",*/\1/p' package.blood)
sign=${BLOODSTREAM_SIGN:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)}
app=dist/Bloodstream.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
blood build bloodstream.main -o "$app/Contents/MacOS/bloodstream"
cp web/index.html assets/AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>${BLOODSTREAM_ID:-local.bloodstream}</string>
<key>CFBundleName</key><string>Bloodstream</string>
<key>CFBundleExecutable</key><string>bloodstream</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Bloodstream shows this Mac's screen to your devices at home.</string>
</dict></plist>
P
# Notarization needs Apple's timestamp; local signatures do without, so they also work offline.
stamp=(--timestamp)
[[ ${sign:--} == - || $sign == "Apple Development:"* ]] && stamp=(--timestamp=none)
codesign --force --options runtime $stamp --sign "${sign:--}" "$app"
codesign --verify --strict "$app"
print "Built $app $version"
