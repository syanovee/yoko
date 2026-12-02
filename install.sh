#!/bin/bash
# Builds yoko from main.swift on your own mac, puts Yoko.app into ~/.yoko,
# makes it start when you log in, and starts it. Nothing is downloaded.
# Remove everything later with:  bash uninstall.sh
set -e
command -v swiftc >/dev/null || { echo "swiftc not found. Run: xcode-select --install"; exit 1; }
SRC="$(cd "$(dirname "$0")" && pwd)"
OUT="$HOME/.yoko"
APP="$OUT/Yoko.app"
AGENT="$HOME/Library/LaunchAgents/com.syanovee.yoko.plist"

launchctl bootout gui/$(id -u) "$AGENT" 2>/dev/null || true
pkill -x Yoko 2>/dev/null || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$HOME/Library/LaunchAgents"
[ -f "$SRC/yoko.icns" ] && cp "$SRC/yoko.icns" "$APP/Contents/Resources/yoko.icns"
swiftc -O "$SRC/main.swift" -o "$APP/Contents/MacOS/Yoko" -framework Cocoa -framework WebKit -framework SwiftUI
cat > "$APP/Contents/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.syanovee.yoko</string>
<key>CFBundleName</key><string>yoko</string>
<key>CFBundleExecutable</key><string>Yoko</string>
<key>CFBundleIconFile</key><string>yoko</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PL
xattr -cr "$APP" 2>/dev/null || true
codesign --force -s - "$APP" || echo "signing skipped"

cat > "$AGENT" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.syanovee.yoko</string>
<key>ProgramArguments</key><array><string>$APP/Contents/MacOS/Yoko</string></array>
<key>RunAtLoad</key><true/>
<key>StandardOutPath</key><string>$OUT/log.txt</string>
<key>StandardErrorPath</key><string>$OUT/log.txt</string>
</dict></plist>
PL
launchctl bootstrap gui/$(id -u) "$AGENT"
echo "yoko started. It will now start by itself when you log in to your Mac."
echo "Logs: $OUT/log.txt"
