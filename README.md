# Gmail Keys for Apple Mail

Gmail-style single-key shortcuts (`j`, `k`, `e`, `r`, `g i`…) in Apple Mail on macOS.

It is one small Swift file that runs in the background. It acts only when Mail is the frontmost app, you're not in a compose window, and the cursor isn't in a text field. Every other keystroke passes through untouched. It installs as a small background app with no Dock icon, no menu bar icon, and no Mail plug-in.

## Shortcuts

| Key | Action |
|---|---|
| `j` / `k` | Next / previous message |
| `e` | Archive |
| `#` | Delete |
| `!` | Move to Junk |
| `r` | Reply |
| `a` | Reply all |
| `f` | Forward |
| `c` | New message |
| `s` | Flag |
| `I` / `U` | Toggle read / unread |
| `/` | Search |
| `z` | Undo |
| `v` | Move to mailbox: type to filter, ↑↓ to choose, Return to move, Esc to cancel. Recent destinations come first |
| `?` | Show this list in Mail |
| `g` then `i` | Go to Inbox |
| `g` then `t` | Go to Sent |
| `g` then `d` | Go to Drafts |
| `g` then `j` | Go to Junk |
| `g` then `#` | Go to Trash |
| `⌃⌥⌘G` | Turn Gmail keys on / off (works in any app) |

Most keys press Mail's own menu shortcut for you, so `e` is Mail's Archive (`⌃⌘A`), `r` is Reply (`⌘R`) and so on. If you've changed those shortcuts in System Settings, the matching key here stops working.

## Install

You need the Xcode Command Line Tools for the Swift compiler. If you're not sure you have them, run this and follow the prompt:

```sh
xcode-select --install
```

Then:

```sh
git clone https://github.com/claycarson/gmail-keys.git
cd gmail-keys
./install.sh
```

The script builds `GmailKeys.app`, installs it in the Applications folder inside your home folder, and starts it now and at every login. Then it opens the Accessibility settings, where you need to do two things by hand:

1. **Allow Accessibility.** In System Settings, click **Privacy & Security** in the sidebar, then the row called **Device Control and Data Access**. On older macOS this row is called **Accessibility**; the item with that name near the top of the sidebar is a different page. Turn on **Gmail Keys**. If it isn't in the list, click **+**, press `⌘⇧G`, paste `~/Applications/GmailKeys.app`, and click Open. The helper picks up the permission within about 10 seconds. You don't need to restart anything.
2. **Allow it to control Mail.** The first time you press `v` or `g` in Mail, macOS asks whether it can control Mail. Click OK. Those two keys use AppleScript, and the rest don't need this permission.

To check it works, open Mail, click a message in the list, and press `?`.

## Updating

```sh
cd gmail-keys
git pull
./install.sh
```

If you have an Apple Development or Developer ID certificate in your keychain (anyone signed into Xcode with an Apple ID has one), `install.sh` signs with it, and the Accessibility permission carries over to new builds.

Without one, the helper is signed ad hoc, and macOS treats each build as a new program. `install.sh` clears the old permission when it updates an ad-hoc build, so **turn Gmail Keys back on in Accessibility after each update** (step 1 above).

## Uninstall

```sh
./install.sh uninstall
```

This removes the app, the login item, and its Accessibility and Automation permissions.

## Troubleshooting

**Nothing happens.** Check the log:

```sh
tail /tmp/gmailkeys.log
```

- `running` means it's working. Make sure Mail is frontmost and the focus is on the message list, not in the search field. Press `⌃⌥⌘G` in case you turned it off.
- `no Accessibility permission yet` means step 1 isn't done. If Gmail Keys is already switched on, the permission is left over from an earlier build, and switching it off and on won't fix it. Run `./install.sh uninstall`, then `./install.sh`, and turn it on again.

**`v` or `g` does nothing.** You may have declined the "control Mail" prompt. Turn it back on in System Settings › Privacy & Security › Automation, under **Gmail Keys** › Mail.

**Restart the helper by hand:**

```sh
launchctl kickstart -k gui/$(id -u)/local.gmailkeys
```

## How it works

`GmailKeys.swift` installs a keyboard event tap, which is why it needs Accessibility. For each key that has a binding, it asks the Accessibility API what's focused. If Mail isn't frontmost, the focus is in a text field, or the window has a Send button (a compose window), it lets the key through. Otherwise it swallows the key and either presses Mail's shortcut or runs a short AppleScript (`v`, `g`, `?`).

The `v` picker is a native panel. It reads every mailbox name in a few bulk Apple Events (about a third of a second for 160 mailboxes), caches the list, and refreshes it in the background each time it opens, so new mailboxes appear on the next `v`.

The keys it sends use US keyboard positions. On other layouts, check the shortcuts before relying on them.

## License

MIT. See [LICENSE](LICENSE).
