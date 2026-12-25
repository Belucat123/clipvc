#!/bin/bash
# Removes the app and its login entry. Your clips stay in ~/Music/clipvc.
launchctl bootout "gui/$UID/local.clipvc" 2>/dev/null
rm -rf "$HOME/Applications/clipvc.app" "$HOME/Library/LaunchAgents/local.clipvc.plist"
echo "clipvc removed."
