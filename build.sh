#!/bin/zsh
# Builds DeskNames and installs it to ~/Applications.
set -e
cd "${0:A:h}"
APP="$HOME/Applications/DeskNames.app"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export SDKROOT=$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
mkdir -p build
swiftc -O -swift-version 5 -enable-bare-slash-regex -target $(uname -m)-apple-macosx14.0 main.swift -o build/DeskNames
mkdir -p "$APP/Contents/MacOS"
cp build/DeskNames "$APP/Contents/MacOS/DeskNames"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.desknames</string>
<key>CFBundleName</key><string>DeskNames</string>
<key>CFBundleExecutable</key><string>DeskNames</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
codesign --force -s - "$APP"
echo "Installed $APP"
