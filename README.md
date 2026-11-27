# Gmail Keys for Mail

Use Gmail's keyboard shortcuts in Apple Mail. Press `j` and `k` to move between messages, `e` to archive, `r` to reply, and so on.

It's a small background app for Mac. Nothing changes in Mail itself, and the keys work only in Mail.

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
| `x` | Check a message, to act on several at once (see [Checking messages](#checking-messages-x)) |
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

The keys only work in Mail's message list. While you're typing a message or in a search field, they type as normal.

## Checking messages (`x`)

Press `x` on a few messages to collect them, then press one key (`e`, `#`, `v`…) to act on all of them at once. A small panel at the bottom of Mail's window lists what you've checked, and the checked messages turn gray.

The details (if `x` ever does something different, that's a bug):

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

Takes about five minutes. You'll use the Terminal app, which is in Applications › Utilities. To run a line below, copy it, paste it into Terminal, and press Return.

**1. Install Apple's developer tools.** Gmail Keys is built on your own Mac, and this is the free Apple software that does it. Paste:

```sh
xcode-select --install
```

A window asks to install the tools: click **Install** and wait until it says it's done. If Terminal says they're already installed, go on to step 2.

**2. Download and install Gmail Keys.** Paste these one at a time:

```sh
git clone https://github.com/claycarson/gmail-keys.git ~/gmail-keys
```

```sh
~/gmail-keys/install.sh
```

The second one takes a minute. When it finishes, a window called **Set Up Gmail Keys for Mail** opens.

**3. Give it the two permissions it asks for.** The window walks you through them, and each one shows **✓ Done** once it's set.

- **See your keystrokes.** Click **Open System Settings**, then **Open System Settings** again in the box macOS shows. In the list that opens, turn on **Gmail Keys for Mail** and enter your password or use Touch ID.
  - The list is under Privacy & Security › **Device Control and Data Access** (on older macOS it's called **Accessibility**). It's not the **Accessibility** item near the top of the Settings sidebar.
  - Gmail Keys for Mail not in the list? Click **+** under it and pick **Gmail Keys for Mail** from the Applications folder in your home folder.
- **Control Mail.** Click **Allow Control of Mail**, then **Allow**.

**4. Click Start Gmail Keys.** Then open Mail, click any message, and press `?` to see every shortcut.

That's it. Gmail Keys starts on its own every time you log in. It has no icon in the Dock or menu bar. Press `⌃⌥⌘G` any time to turn it off or on.

Closed the setup window too early? Open **Gmail Keys for Mail** from the Applications folder in your home folder and it comes back.

## Updating

Paste these one at a time:

```sh
git -C ~/gmail-keys pull
```

```sh
~/gmail-keys/install.sh
```

If the setup window opens again, turn the permission back on the same way (see [Permissions across updates](#permissions-across-updates)).

## Uninstall

```sh
~/gmail-keys/install.sh uninstall
```

This removes the app, its login item and its permissions. You can then delete the `gmail-keys` folder in your home folder.

## Troubleshooting

**The keys do nothing.**

- Make sure Mail is the frontmost app and a message in the list is selected. The keys are ignored while you're typing in a field or writing a message.
- Press `⌃⌥⌘G`. You may have turned Gmail Keys off.
- Open **Gmail Keys for Mail** from the Applications folder in your home folder. If a permission is missing, the setup window opens and shows which one.

**Gmail Keys for Mail is switched on in Settings, but setup still says Waiting.** The entry is left over from an earlier build, and switching it off and on doesn't fix that. Uninstall it, install it again, and go through setup once more (see [Uninstall](#uninstall) and [Install](#install)).

**`v` or `g` does nothing.** You may have said no to "control Mail". Turn it back on in System Settings › Privacy & Security › Automation › Gmail Keys for Mail › Mail.

**Settings also lists `gmailkeys` (lowercase) or `GmailKeys`.** Those are from older versions. Select each one and click **−**. Only **Gmail Keys for Mail** is needed.

**Still stuck?** The log says what it's doing:

```sh
tail /tmp/gmailkeys.log
```

`running` means the shortcuts are on. `showing setup` means a permission is missing.

## How it works

The rest is for the curious and for anyone changing the code.

### What's in the repo

- `GmailKeys.swift` is the whole app, in one file.
- `install.sh` compiles it with `swiftc`, wraps it in `~/Applications/Gmail Keys for Mail.app` (bundle ID `local.gmailkeys`, no Dock icon), signs it, and starts it with a LaunchAgent (`~/Library/LaunchAgents/local.gmailkeys.plist`). It logs to `/tmp/gmailkeys.log`.
- Opening the app from Finder restarts the LaunchAgent's copy instead of starting a second one, so only one ever runs.

### Keys

The app installs a keyboard event tap, which is why it needs the keystroke permission. For each key that has a binding, it asks the Accessibility API what's focused. If Mail isn't frontmost, the focus is in a text field, or the window has a Send button (a compose window), the key passes through. Otherwise the app swallows it and does the action.

Simple keys (`j`, `k`, `r`, `a`, `f`, `c`, `/`, `z`) send Mail's own menu shortcut, so `r` is Mail's `⌘R`. If you've changed Mail's shortcuts in System Settings, the matching key stops working. These use US keyboard positions, so on other layouts, check them before relying on them.

Message actions (`e`, `#`, `!`, `s`, `I`, `U`, `v`) press Mail's menu items through Accessibility (Message › Archive, Message › Move to › …). Pressing a menu item returns once Mail has run the command, so there's no guessing at delays. If an item is missing or disabled, the app falls back to the shortcut, or for `s`, to AppleScript, because the flag shortcut `⇧⌘L` is often taken by other apps' global hotkeys.

AppleScript runs in-process through `NSAppleScript`, compiled once per script and run on one serial queue: 3–5 ms per call, against about 200 ms for spawning `osascript`.

### Why menus and not AppleScript

For Gmail accounts, Mail's AppleScript sees every message as its copy in `[Gmail]/All Mail`, even ones in the Inbox. A scripted move only adds a Gmail label and leaves the message in the Inbox, and a scripted archive does nothing. Mail's own commands do the right thing, so actions go through the menus.

AppleScript's `set selected messages` is also unreliable: it sometimes highlights different messages than it was given. Setting `AXSelectedRows` on Mail's message table (AX identifier `Mail.messageList`) is exact.

### `x`

Checks live in the app, not in Mail's selection, so `j` / `k` stay plain arrow keys. A check is keyed by the row's sender, subject and date cells, read from the message table. To act on checks, the app sets the table's highlight to exactly those rows, confirms it took, presses the menu item, and, for `s` / `I` / `U`, puts your old highlight back.

The gray flag uses Mail's flag index 6. When a message is checked, the app reads its reference (`message id … of mailbox … of account id …`) through OSAKit and saves its own flag in the app's preferences. Clearing the checks sets each message's flag back from that, before any archive or move, and a launch after a crash restores whatever is left.

The panel is a non-activating `NSPanel` placed on Mail's main window. While Mail is in front it floats above Mail's windows. Otherwise it's a normal window stacked directly above Mail's window, so other apps cover it like they cover Mail. It hides when Mail's window isn't on screen.

### `v`

The picker is a native panel. It reads every mailbox name in a few bulk Apple Events (about a third of a second for 160 mailboxes), caches the list, and refreshes it in the background each time it opens, so new mailboxes appear on the next `v`. It moves by pressing the matching item in Mail's Message › Move to menu.

### Permissions across updates

If you have an Apple Development or Developer ID certificate in your keychain (anyone signed into Xcode with an Apple ID has one), `install.sh` signs with it, and macOS keeps the permissions across rebuilds.

Without one, the app is signed ad hoc, and macOS treats each build as a new program. `install.sh` clears the old permission so the switch in Settings doesn't show a stale "on", and the setup window opens again.

The setup window checks the keystroke permission by running a child process (`--check-trust`), because `AXIsProcessTrusted()` caches its answer for the life of the process.

## License

MIT. See [LICENSE](LICENSE).
