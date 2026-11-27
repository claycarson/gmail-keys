#!/bin/zsh
# Build GmailKeys.app, sign it, and start it at login via a LaunchAgent.
# Usage:  ./install.sh            build + install + start
#         ./install.sh uninstall  stop + remove (and clear its permissions)
set -euo pipefail

LABEL="local.gmailkeys"
APP="$HOME/Applications/GmailKeys.app"
BIN="$APP/Contents/MacOS/GmailKeys"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
OLD_DEST="$HOME/Library/Application Support/GmailKeys"   # pre-app layout
DOMAIN="gui/$(id -u)"
AX_PANE="x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"

stop_agent() { launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true; }

if [[ "${1:-}" == "uninstall" ]]; then
  stop_agent
  rm -f "$PLIST"
  rm -rf "$APP" "$OLD_DEST"
  tccutil reset Accessibility "$LABEL" >/dev/null 2>&1 || true
  tccutil reset AppleEvents "$LABEL" >/dev/null 2>&1 || true
  echo "Removed Gmail Keys and its permissions."
  echo "If System Settings > Privacy & Security > Accessibility still lists 'gmailkeys'"
  echo "(lowercase, from an older version), select it and click − ."
  exit 0
fi

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Swift compiler not found. Run:  xcode-select --install   then re-run this script."
  exit 1
fi

cd "$(dirname "$0")"
REINSTALL=0
[[ -d "$APP" ]] && REINSTALL=1

# Stop the running copy before replacing its files.
stop_agent
rm -rf "$OLD_DEST"
mkdir -p "$APP/Contents/MacOS" "$HOME/Library/LaunchAgents"

echo "Building…"
xcrun swiftc -O -o "$BIN" GmailKeys.swift -framework Cocoa -framework ApplicationServices

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>Gmail Keys</string>
  <key>CFBundleDisplayName</key><string>Gmail Keys</string>
  <key>CFBundleExecutable</key><string>GmailKeys</string>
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
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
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
echo "1. In System Settings, click Privacy & Security in the sidebar, then the row called"
echo "   Device Control and Data Access (named Accessibility on older macOS; not the"
echo "   Accessibility item near the top of the sidebar). Turn on 'Gmail Keys'."
echo "   If it isn't listed, click + and choose GmailKeys in your home folder's Applications."
echo "   It starts working within about 10 seconds. No restart needed."
echo "2. The first time you press v or g in Mail, allow it to control Mail."
echo
echo "Log: /tmp/gmailkeys.log    Toggle: ⌃⌥⌘G    Remove: ./install.sh uninstall"
open "$AX_PANE" 2>/dev/null || true
