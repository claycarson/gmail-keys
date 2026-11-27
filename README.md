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
| `x` | Check a message (see [Checking messages](#checking-messages-x)) |
| `I` / `U` | Mark read / mark unread |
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

## Checking messages (`x`)

This is what `x` is meant to do. If it does something else, that's a bug.

- `x` checks the highlighted message. A conversation is one checked row, and actions apply to the whole conversation. `x` on a checked message unchecks it.
- If you've highlighted several messages with shift-click or ⌘-click and nothing is checked yet, `x` checks all of them.
- Checked messages get Mail's gray flag so you can spot them in the list. On a Gmail account that also stars them in Gmail while they're checked. When the checks clear, each message gets its own flag back (or none), and that happens before `e`, `#`, `!` or `v` act, so nothing is archived or moved with the gray flag. If the app quits while messages are checked, it puts their flags back the next time it starts.
- A panel at the bottom center of Mail's window lists the checked subjects. It sits on Mail's window: it stays when you switch to another app, and that app's windows cover it the same way they cover Mail.
- Mail's blue highlight is just the message you're on, so `j` / `k` and clicking move it without touching the checks.
- `e`, `#`, `!`, `v`, `s`, `I` and `U` act on the checked messages only. With nothing checked, they act on what Mail has highlighted.
- After `e`, `#`, `!` or `v`, the checks clear and Mail moves on to the next message. After `s`, `I` or `U`, the checks stay.
- `s` on checked messages sets the flag they keep when the checks clear: flagged, unless they all are already, then unflagged. The panel marks those rows with ⚑, since the gray flag stays until then.
- `Esc` clears the checks, and so does any `g` navigation.
- If a checked message isn't in the list on screen (you've switched mailboxes, say), nothing happens and a notification says why.

## Install

**1. Get the Swift compiler.** Gmail Keys is built on your Mac, which needs Apple's Command Line Tools. If you're not sure you have them, open Terminal and run:

```sh
xcode-select --install
```

If a window appears, click Install and wait for it to finish. If it says the tools are already installed, you're set.

**2. Download and install.** In Terminal:

```sh
git clone https://github.com/claycarson/gmail-keys.git
cd gmail-keys
./install.sh
```

This builds an app called **Gmail Keys for Mail**, puts it in the Applications folder inside your home folder, and starts it now and at every login. It has no Dock icon.

**3. Follow the Set Up Gmail Keys for Mail window.** A window opens and walks you through two permissions. Each step shows **✓ Done** once macOS has it.

- **Let Gmail Keys see your keystrokes.** Click **Open System Settings**. macOS shows its own dialog: click **Open System Settings** there too. Under **Privacy & Security**, open **Device Control and Data Access** (called **Accessibility** on older macOS), and turn on **Gmail Keys for Mail**. macOS asks for your password or Touch ID.
  - Don't use the **Accessibility** item near the top of the Settings sidebar. That page is for vision and hearing features.
  - If Gmail Keys for Mail isn't in the list, click **+** below it and choose **Gmail Keys for Mail** from the Applications folder in your home folder. You can also click **Show App in Finder** in the setup window and drag the app into the list.
- **Let Gmail Keys control Mail.** Click **Allow Control of Mail**, then **Allow** in the dialog. This opens Mail if it isn't running. Only `v`, `g`, `I` and `U` need this.

**4. Click Start Gmail Keys.** Open Mail, click a message in the list, and press `?` to see every shortcut.

If you close the setup window before it's done, open **Gmail Keys for Mail** from the Applications folder in your home folder and the window comes back. Opening the app while it's already running just confirms it with a notification.

## Updating

```sh
cd gmail-keys
git pull
./install.sh
```

If you have an Apple Development or Developer ID certificate in your keychain (anyone signed into Xcode with an Apple ID has one), `install.sh` signs with it, and your permissions carry over to the new build.

Without one, the app is signed ad hoc, and macOS treats each build as a new program. `install.sh` clears the old permission, and the setup window opens again so you can turn it back on.

## Uninstall

```sh
./install.sh uninstall
```

This removes the app, the login item, and its permissions.

## Troubleshooting

**The keys do nothing.**

- Make sure Mail is the frontmost app and a message in the list is selected. The keys are ignored while you're typing in a field or writing a message.
- Press `⌃⌥⌘G`. You may have turned Gmail Keys off.
- Open **Gmail Keys for Mail** from the Applications folder in your home folder. If a permission is missing, the setup window opens and shows which one.

**Gmail Keys for Mail is switched on in Settings, but setup still says Waiting.** The entry is left over from an earlier build, and switching it off and on doesn't fix that. Run `./install.sh uninstall`, then `./install.sh`, and go through setup again.

**`v` or `g` does nothing.** You may have said no to "control Mail". Turn it back on in System Settings › Privacy & Security › Automation › Gmail Keys for Mail › Mail.

**Settings also lists `gmailkeys` (lowercase) or `GmailKeys`.** Those are from older versions. Select each one and click **−**. Only **Gmail Keys for Mail** is needed.

**Still stuck?** The log says what it's doing:

```sh
tail /tmp/gmailkeys.log
```

`running` means the shortcuts are on. `showing setup` means a permission is missing.

## How it works

`GmailKeys.swift` installs a keyboard event tap, which is why it needs Accessibility. For each key that has a binding, it asks the Accessibility API what's focused. If Mail isn't frontmost, the focus is in a text field, or the window has a Send button (a compose window), it lets the key through. Otherwise it swallows the key and either presses Mail's shortcut or runs a short AppleScript (`v`, `g`, `?`).

The `v` picker is a native panel. It reads every mailbox name in a few bulk Apple Events (about a third of a second for 160 mailboxes), caches the list, and refreshes it in the background each time it opens, so new mailboxes appear on the next `v`.

`x` keeps its own checked list instead of changing Mail's selection, so `j` / `k` stay ordinary arrow keys. To act on checked messages, it highlights exactly those rows in Mail's message list through Accessibility, confirms the highlight, then uses Mail's own command (Archive, Delete, Move to…). It goes through Mail's commands rather than AppleScript because, for Gmail accounts, AppleScript sees every message as its All Mail copy: a scripted move only adds a label and leaves the message in the Inbox. `v` presses the matching item in Mail's Message › Move to menu for the same reason.

The keys it sends use US keyboard positions. On other layouts, check the shortcuts before relying on them.

## License

MIT. See [LICENSE](LICENSE).
