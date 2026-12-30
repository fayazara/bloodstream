#!/bin/zsh
# Installs Bloodstream.app in ~/Applications and starts it now and at login.
# usage: install.sh [port]       (default 7500)
# Uses the Bloodstream.app beside this script, as in a release download, or builds one.
set -euo pipefail
here=${0:A:h}
port=${1:-7500}
label=${BLOODSTREAM_LABEL:-local.bloodstream}
app="$HOME/Applications/Bloodstream.app"
plist="$HOME/Library/LaunchAgents/$label.plist"
logs="$HOME/Library/Logs/Bloodstream.log"

if [[ -d $here/Bloodstream.app ]]; then
  new="$here/Bloodstream.app"
else
  # Keep the identifier already installed: the macOS permissions belong to it.
  id=$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist" 2>/dev/null) || id=local.bloodstream
  BLOODSTREAM_ID=$id "$here/build.sh"
  new="$here/../dist/Bloodstream.app"
fi
codesign --verify --strict "$new"

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
launchctl bootout "gui/$UID/$label" 2>/dev/null || true
rm -rf "$app"
ditto "$new" "$app"
cat > "$plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>
<string>$app/Contents/MacOS/bloodstream</string><string>serve</string>
<string>--page</string><string>$app/Contents/Resources/index.html</string>
<string>--port</string><string>$port</string>
</array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ThrottleInterval</key><integer>2</integer>
<key>ProcessType</key><string>Interactive</string>
<key>LimitLoadToSessionType</key><string>Aqua</string>
<key>StandardErrorPath</key><string>$logs</string>
</dict></plist>
P
for i in {1..20}; do launchctl bootstrap "gui/$UID" "$plist" 2>/dev/null && break; sleep .5; done
for i in {1..20}; do
  if curl -fsS -m 2 -o /dev/null "http://localhost:$port/health" 2>/dev/null; then
    print "Bloodstream is running."
    print "  Open         http://$(scutil --get LocalHostName).local:$port"
    print "  Access code  $("$app/Contents/MacOS/bloodstream" code)"
    print "  Then allow Bloodstream under Screen Recording and Accessibility in"
    print "  System Settings > Privacy & Security."
    exit 0
  fi
  sleep .5
done
print -u2 "Bloodstream did not start; see $logs"; exit 1
