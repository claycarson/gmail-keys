#!/bin/zsh
# Build "Gmail Keys for Mail.app", sign it, and start it at login via a LaunchAgent.
# Usage:  ./install.sh            build + install + start
#         ./install.sh uninstall  stop + remove (and clear its permissions)
set -euo pipefail

LABEL="local.gmailkeys"
NAME="Gmail Keys for Mail"
APP="$HOME/Applications/$NAME.app"
BIN="$APP/Contents/MacOS/$NAME"
OLD_APP="$HOME/Applications/GmailKeys.app"            # before the rename
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
OLD_DEST="$HOME/Library/Application Support/GmailKeys"   # pre-app layout
DOMAIN="gui/$(id -u)"

# The pre-app version left a lowercase "gmailkeys" row in Settings that only
# a click can remove (it has no bundle ID for tccutil).
old_entry_hint() {
  local db="/Library/Application Support/com.apple.TCC/TCC.db"
  if sqlite3 "$db" "select 1 from access where client like '%/GmailKeys/gmailkeys'" 2>/dev/null | grep -q 1; then
    echo
    echo "Clean-up: Settings still lists 'gmailkeys' (lowercase) from an older version."
    echo "In Privacy & Security > Device Control and Data Access, select it and click − ."
  fi
}

stop_agent() { launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true; }

if [[ "${1:-}" == "uninstall" ]]; then
  stop_agent
  rm -f "$PLIST"
  rm -rf "$APP" "$OLD_APP" "$OLD_DEST"
  tccutil reset Accessibility "$LABEL" >/dev/null 2>&1 || true
  tccutil reset AppleEvents "$LABEL" >/dev/null 2>&1 || true
  echo "Removed Gmail Keys and its permissions."
  old_entry_hint
  exit 0
fi

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Swift compiler not found. Run:  xcode-select --install   then re-run this script."
  exit 1
fi

cd "$(dirname "$0")"
REINSTALL=0
[[ -d "$APP" || -d "$OLD_APP" ]] && REINSTALL=1

# Stop the running copy before replacing its files.
stop_agent
rm -rf "$OLD_DEST" "$OLD_APP"
mkdir -p "$APP/Contents/MacOS" "$HOME/Library/LaunchAgents"

echo "Building…"
xcrun swiftc -O -o "$BIN" GmailKeys.swift -framework Cocoa -framework ApplicationServices -framework OSAKit

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleExecutable</key><string>$NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key>
  <string>Gmail Keys moves messages and switches mailboxes in Mail.</string>
</dict>
</plist>
EOF

# Sign with a developer certificate if there is one: macOS then keeps the
# permissions across rebuilds. Otherwise sign ad hoc (permissions reset on update).
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
  | awk '/"(Apple Development|Developer ID Application):/ {print $2; exit}')
STABLE=0
if [[ -n "$IDENTITY" ]] && codesign --force --sign "$IDENTITY" "$APP" 2>/dev/null; then
  STABLE=1
  echo "Signed with your developer certificate."
else
  codesign --force --sign - "$APP"
fi

# An ad-hoc rebuild is a new program to macOS: clear the old grant so the
# switch in Settings tells the truth.
if (( REINSTALL && !STABLE )); then
  tccutil reset Accessibility "$LABEL" >/dev/null 2>&1 || true
fi

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string></array>
  <key>AssociatedBundleIdentifiers</key><array><string>$LABEL</string></array>
  <key>EnvironmentVariables</key><dict><key>GMAILKEYS_AGENT</key><string>1</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>/tmp/gmailkeys.log</string>
  <key>StandardErrorPath</key><string>/tmp/gmailkeys.log</string>
</dict>
</plist>
EOF

launchctl bootstrap "$DOMAIN" "$PLIST"

echo
echo "Installed $APP and started it."
echo
echo "A Set Up Gmail Keys for Mail window walks you through the two permissions it needs:"
echo "  1. Privacy & Security > Device Control and Data Access (Accessibility on older"
echo "     macOS): turn on Gmail Keys for Mail."
echo "  2. Allow it to control Mail."
echo "Then click Start, open Mail, and press ? for the list of shortcuts."
echo
echo "Closed the window by mistake? Open \"$NAME\" from the Applications folder"
echo "in your home folder to bring it back."
echo
echo "Log: /tmp/gmailkeys.log    Toggle: ⌃⌥⌘G    Remove: ./install.sh uninstall"
old_entry_hint
