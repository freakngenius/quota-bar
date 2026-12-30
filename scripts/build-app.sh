#!/bin/bash
# Builds dist/Quota Bar.app and signs it, so the Keychain keeps recognizing the app after a rebuild.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --scratch-path .build/release-app
app="dist/Quota Bar.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release-app/release/QuotaBar "$app/Contents/MacOS/QuotaBar"
cp -R Sources/QuotaBar/Logos "$app/Contents/Resources/Logos"
cp Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.kylekesterson.quotabar</string>
<key>CFBundleName</key><string>Quota Bar</string>
<key>CFBundleExecutable</key><string>QuotaBar</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.1.0</string>
<key>CFBundleVersion</key><string>2</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --options runtime --sign "${identity:--}" "$app"
codesign --verify --strict "$app"
echo "Built $app"
