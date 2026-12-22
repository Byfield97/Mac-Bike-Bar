#!/bin/bash
# Builds BikeBar.app next to this script. Requires Xcode Command Line Tools
# (install with: xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

APP="BikeBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# App icon: uses AppIcon.icns if present (regenerate it with ./make-icon.sh).
if [ -f AppIcon.icns ]; then
    cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

swiftc -O -whole-module-optimization -Xlinker -dead_strip \
    BikeBar.swift -o "$APP/Contents/MacOS/BikeBar" \
    -framework AppKit -framework QuartzCore -framework ServiceManagement
strip -x "$APP/Contents/MacOS/BikeBar"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>BikeBar</string>
    <key>CFBundleIdentifier</key><string>local.bikebar</string>
    <key>CFBundleExecutable</key><string>BikeBar</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.1</string>
    <key>CFBundleVersion</key><string>2</string>
    <key>LSMinimumSystemVersion</key><string>11.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

codesign --force --sign - "$APP" >/dev/null 2>&1 || true
touch "$APP"   # nudge Finder to pick up a changed icon

echo "Built $APP — run it with: open $APP"
