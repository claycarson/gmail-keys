#!/bin/zsh
# Build GmailKeys, sign it, and start it at login via a LaunchAgent.
# Usage:  ./install.sh            build + install + start
#         ./install.sh uninstall  stop + remove
set -euo pipefail

LABEL="local.gmailkeys"
DEST="$HOME/Library/Application Support/GmailKeys"
BIN="$DEST/gmailkeys"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"
AX_PANE="x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"

if [[ "${1:-}" == "uninstall" ]]; then
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  rm -f "$PLIST"
  rm -rf "$DEST"
  echo "Removed. Also delete 'gmailkeys' from System Settings > Privacy & Security > Accessibility."
  exit 0
fi

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Swift compiler not found. Run:  xcode-select --install   then re-run this script."
  exit 1
fi

cd "$(dirname "$0")"
REINSTALL=0
[[ -f "$BIN" ]] && REINSTALL=1
mkdir -p "$DEST" "$HOME/Library/LaunchAgents"

echo "Building…"
xcrun swiftc -O -o "$BIN" GmailKeys.swift -framework Cocoa -framework ApplicationServices
# Sign with a developer certificate if there is one: macOS then keeps the
# Accessibility grant across rebuilds. Otherwise sign ad hoc (re-grant after updates).
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
  | awk '/"(Apple Development|Developer ID Application):/ {print $2; exit}')
STABLE=0
if [[ -n "$IDENTITY" ]] && codesign --force --sign "$IDENTITY" --identifier "$LABEL" "$BIN" 2>/dev/null; then
  STABLE=1
  echo "Signed with your developer certificate."
else
  codesign --force --sign - --identifier "$LABEL" "$BIN"
fi

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>/tmp/gmailkeys.log</string>
  <key>StandardErrorPath</key><string>/tmp/gmailkeys.log</string>
</dict>
</plist>
EOF

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
launchctl bootstrap "$DOMAIN" "$PLIST"

echo
echo "Installed and started."
if (( REINSTALL && !STABLE )); then
  echo
  echo "This was a reinstall. macOS treats the new build as a different program, so the old"
  echo "Accessibility entry no longer counts even if its switch still looks on:"
  echo "  select 'gmailkeys' in the list, click −, then click + and add it again."
fi
echo
echo "1. Turn on 'gmailkeys' in System Settings > Privacy & Security > Accessibility."
echo "   If it isn't listed, click + , press ⌘⇧G, and paste:"
echo "   $BIN"
echo "   It starts working within about 10 seconds. No restart needed."
echo "2. The first time you press v or g in Mail, allow it to control Mail."
echo
echo "Log: /tmp/gmailkeys.log    Toggle: ⌃⌥⌘G    Remove: ./install.sh uninstall"
open "$AX_PANE" 2>/dev/null || true
