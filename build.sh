#!/bin/sh
# Builds SubConvert and installs it in ~/Applications.
set -e
cd "$(dirname "$0")"
app="$HOME/Applications/SubConvert.app"
mkdir -p build "$app/Contents/MacOS" "$app/Contents/Resources"
cp AppIcon.icns "$app/Contents/Resources/"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macosx26.0 Engine.swift App.swift -o build/SubConvert
build/SubConvert --selftest
cp build/SubConvert "$app/Contents/MacOS/SubConvert"
cat > "$app/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.subconvert</string>
<key>CFBundleName</key><string>SubConvert</string>
<key>CFBundleExecutable</key><string>SubConvert</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.3</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>CFBundleTypeExtensions</key><array><string>mkv</string><string>webm</string><string>srt</string><string>vtt</string><string>ass</string></array>
</dict><dict>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>LSItemContentTypes</key><array><string>public.movie</string><string>public.folder</string></array>
</dict></array>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
codesign --force --sign - "$app"
echo "Installed $app"
