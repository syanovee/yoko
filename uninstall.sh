#!/bin/bash
# Removes yoko: the app, its autostart, its settings and its saved fomo session.
AGENT="$HOME/Library/LaunchAgents/com.syanovee.yoko.plist"
launchctl bootout gui/$(id -u) "$AGENT" 2>/dev/null || true
pkill -x Yoko 2>/dev/null || true
rm -f "$AGENT"
rm -rf "$HOME/.yoko"
defaults delete com.syanovee.yoko 2>/dev/null || true
rm -rf "$HOME/Library/WebKit/com.syanovee.yoko"
rm -rf "$HOME/Library/HTTPStorages/com.syanovee.yoko"
rm -f "$HOME/Library/HTTPStorages/com.syanovee.yoko.binarycookies"
rm -rf "$HOME/Library/Caches/com.syanovee.yoko"
echo "yoko removed."
