#!/bin/zsh
# Stops and removes Bloodstream, with its access code and log.
label=${BLOODSTREAM_LABEL:-local.bloodstream}
launchctl bootout "gui/$UID/$label" 2>/dev/null
rm -rf "$HOME/Applications/Bloodstream.app" "$HOME/Library/Application Support/Bloodstream"
rm -f "$HOME/Library/LaunchAgents/$label.plist" "$HOME/Library/Logs/Bloodstream.log"
print "Bloodstream is removed. You can also delete it from Privacy & Security in System Settings."
