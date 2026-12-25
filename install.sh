#!/bin/bash
# Installs to ~/Applications and keeps it running: starts at login, restarts after a crash.
set -euo pipefail
cd "$(dirname "$0")"
APP="$HOME/Applications/clipvc.app"
PL="$HOME/Library/LaunchAgents/local.clipvc.plist"
launchctl bootout "gui/$UID/local.clipvc" 2>/dev/null || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
rm -rf "$APP"; cp -R build/clipvc.app "$APP"
cat > "$PL" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.clipvc</string>
<key>ProgramArguments</key><array><string>$APP/Contents/MacOS/clipvc</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
<key>ProcessType</key><string>Interactive</string>
<key>StandardErrorPath</key><string>$HOME/Library/Logs/clipvc.log</string>
</dict></plist>
P
sleep 1
launchctl bootstrap "gui/$UID" "$PL"
echo "clipvc is running."
