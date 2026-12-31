#!/bin/bash
# Builds Rimslide on this Mac and installs it in your own Applications folder.
# Usage: bash install.sh
# Remove: quit Rimslide, then delete ~/Applications/Rimslide.app
set -euo pipefail
cd "$(dirname "$0")"

exec > >(tee install.log) 2>&1  # keep a copy of the output for troubleshooting

APP="$HOME/Applications/Rimslide.app"
ID="io.github.maheen-joga.rimslide"

if [ "$(uname)" != "Darwin" ]; then
    echo "Run this on your Mac."
    exit 1
fi
if [ ! -f Rimslide.m ] || [ ! -f assets/Rimslide.icns ]; then
    echo "Keep install.sh in the same folder as Rimslide.m and assets."
    exit 1
fi
if ! xcode-select -p >/dev/null 2>&1; then
    echo "Apple's command line tools are missing. Click Install in the window"
    echo "that opens, wait for it to finish, then run this script again."
    xcode-select --install
    exit 1
fi

BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT
echo "Building..."
clang -O2 -fobjc-arc -Wall -mmacosx-version-min=12.0 \
    -framework Cocoa -framework ApplicationServices \
    Rimslide.m -o "$BUILD/Rimslide"

pkill -x Rimslide 2>/dev/null || true
if [ -d "$APP" ]; then
    # macOS ties the permission to the exact build, so clear the old one.
    tccutil reset Accessibility "$ID" >/dev/null 2>&1 || true
    rm -rf "$APP"
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/Rimslide" "$APP/Contents/MacOS/Rimslide"
cp assets/Rimslide.icns "$APP/Contents/Resources/Rimslide.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Rimslide</string>
    <key>CFBundleIconFile</key><string>Rimslide</string>
    <key>CFBundleIdentifier</key><string>$ID</string>
    <key>CFBundleName</key><string>Rimslide</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>12.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP"
open "$APP"

echo "Done. Turn on Rimslide in System Settings > Privacy & Security > Accessibility."
