# Session Notes — 2026-11-27

## What's done

- Gmail-style single-key shortcuts for Apple Mail, as one Swift file (`GmailKeys.swift`) plus `install.sh`. Public on GitHub at claycarson/gmail-keys, every commit pushed (latest 50b06bc).
- Installs as `~/Applications/Gmail Keys for Mail.app`:
  - LSUIElement, so no Dock icon. Bundle ID `local.gmailkeys`; the executable is also named `Gmail Keys for Mail`.
  - Started by the LaunchAgent `~/Library/LaunchAgents/local.gmailkeys.plist`, which sets `GMAILKEYS_AGENT=1` and `KeepAlive` → `SuccessfulExit=false`.
  - Logs to `/tmp/gmailkeys.log`.
- The `v` move picker is fast now:
  - It's a native NSPanel with type-to-filter. Recent destinations rank first, and rows are an NSTableCellView with the label centered vertically.
  - It reads mailboxes in bulk Apple Events, about 0.3 s for 160 mailboxes, and keeps them cached.
- Setup window ("Set Up Gmail Keys for Mail"), shown whenever Accessibility is missing:
  - Step 1 covers Accessibility, with Open System Settings and Show App in Finder buttons.
  - Step 2 asks for permission to control Mail through `AEDeterminePermissionToAutomateTarget`.
  - It polls every 1.5 s, and each step ticks to ✓ Done once granted.
  - The Start button calls `execv`s itself to restart into run mode.
  - Closing the window before Accessibility is granted exits 0, so launchd leaves the app stopped.
- `x` checks messages, Gmail style. The agreed behavior is the README's "Checking messages" section (Clay's answers, 2026-11-27), which is the spec.
  - Checks live on `selectionQueue` as `Check(key, subject)`. The key is a row's first three text fields (sender, subject, date) from Mail's message table (`AXIdentifier` "Mail.messageList").
  - An action on checks calls `selectChecked()`. That sets the table's `AXSelectedRows` to the matching rows and confirms them, then sends Mail's own shortcut. Keys that keep the checks (`s`/`I`/`U`) put the old highlight back afterwards.
  - `v` presses Message › Move to › account › path in Mail's menu bar (`pressMoveMenu`), with or without checks.
  - `I`/`U` set `read status` on Mail's selection by AppleScript. That's a per-message property, so it works for Gmail.
- CheckHUD: non-activating panel at the bottom center of Mail's main window, re-placed every 0.5 s, never hidden on app switch (Clay's call). Rounded corners and shadow come from `NSVisualEffectView.maskImage`.
- Opening the app from Finder runs `launchctl kickstart -k gui/<uid>/local.gmailkeys` and exits, so only one copy ever runs. If it's already running, reopening it shows a "running" notification.
- The README covers a step-by-step install that matches the setup window, plus updating, uninstall and troubleshooting.
- The machine-setup repo (`~/Documents/Repositories/macintosh`) clones the repo and runs `install.sh` from its `setup.sh`, and its README points at the setup window. Both are pushed.

## What's next

- Clay confirmed on 2026-11-27: `x` turns messages gray and `Esc` restores their flags, `x`+`e` archives with no gray left, and the panel sits behind other apps. Not yet confirmed: `s` on checked messages (the ⚑ marker), and `v` with nothing checked.
- Untested: collapsed conversations in the AX table, and checked rows that have scrolled out of view. `AXRows` should include off-screen rows, but that hasn't been checked.
- Run the full new-user flow once and watch the setup window end to end. It has never been seen on screen, because the permission was already granted on the dev Mac.
  ```
  ~/Documents/Repositories/gmail-keys/install.sh uninstall
  ```
  ```
  ~/Documents/Repositories/gmail-keys/install.sh
  ```
- On the dev Mac, remove the stale lowercase `gmailkeys` row (and any `GmailKeys` row) from Privacy & Security › Device Control and Data Access with **−**.
- Untested: the ad-hoc-signed path, meaning a Mac without an Apple Development or Developer ID certificate. There, `install.sh` resets the Accessibility grant on every update.
- Install without Terminal: planned in `docs/DISTRIBUTION-PLAN.md` (notarized download, SMAppService login item, status window with Uninstall). Waits on Clay joining the paid Apple Developer Program.
- Possible later: support keyboard layouts other than US (the keys it sends use ANSI virtual key codes).

## Current blockers

None. The leftover lowercase `gmailkeys` entry can only be removed by hand, because it has no bundle ID for `tccutil`.

## Files modified

- `GmailKeys.swift`: the `// MARK: - x: check messages` section (after `var picker`), plus the keymap, the Esc/`g` handling in `handle()`, the mouse clause in `callback`, and the tap mask. `runAppleScriptCapturing` gained `sourceForm:` (`-ss`).
- `README.md`: the `x` row in the shortcuts table and a paragraph in How it works.
- `GmailKeys.swift`: picker cell (`makeCell`), and everything from `// MARK: - Setup window` to the end. That covers `trustedNow`, `mailPermission`, `relaunch`, `SetupController`, `AppDelegate`, startup and `startEventTap`.
- `install.sh`:
  - New variables `NAME` and `OLD_APP` (the pre-rename `GmailKeys.app`, removed on install and uninstall).
  - `old_entry_hint`, which reads the system TCC.db and only prints if that read works.
  - The agent plist gets the env var and the new KeepAlive setting.
  - New closing text.
- `README.md`: the Install, Updating, Uninstall and Troubleshooting sections were rewritten.
- Outside this repo: `~/Documents/Repositories/macintosh/setup.sh` and its README, plus the gmail-keys entry in `~/Documents/Repositories/conductor/projects.toml` (local only, no remote).

## Key decisions made

- **How `x` refers to messages.** `osascript -ss` returns `message id N of mailbox "…" of account id "…"`. Compiling that text back FAILS with "Expected “:”, etc. but found number (-2741)", because `message id` is also a property in Mail's dictionary. `refPattern` rebuilds each reference as `«class mssg» id N of …`.
- **Actions apply to the checked messages only (Gmail behavior)**, even though the current message is highlighted too. Clay had accepted acting on everything selected; this is safer, especially for `#`, and the HUD count shows exactly what an action will hit.
- **Speed pass (2026-11-27).**
  - AppleScript now runs in-process (`runScript`): each script is compiled once and run on one serial `scriptQueue`. It takes 3–5 ms after a ~100 ms first call, against ~200 ms for each `osascript` spawn, and the launch warm-up eats that first call. Only `notify` and `?` still spawn `osascript`, because they can block.
  - The message list is cached (`cachedList`) for as long as it belongs to Mail's main window.
  - Rows are read by Mail's cell identifiers (`addressLabel`, `subjectLabel`, `dateLabel`, `disclosureButton`).
  - Actions on checks press the menu item through AX, which returns after Mail runs the command, so there's no fixed 0.2 s wait. A missing or disabled item falls back to the shortcut plus the wait. Menu items read as disabled while Mail isn't frontmost.
  - `I`/`U` with one plain row and no checks press Mail's "Mark as Read"/"Mark as Unread". That toggle is trusted only in that case; conversations, several rows and checks go by script.
- **Gray flags on checked messages (2026-11-27, Clay OK'd the Gmail stars).**
  - `flagWas` (ref → own flag index, -1 = none) is saved in UserDefaults, and `restoreLeftoverFlags` runs at launch.
  - References come from OSAKit's `executeAndReturnDisplayValue`, which gives the `-ss` text in-process. A mailbox's `name` is "All Mail" but its reference says "[Gmail]/All Mail", so references can't be built from names.
  - The panel is `.floating` only while Mail is in front. Otherwise it's `.normal` and `order(.above, relativeTo:)` Mail's window, which works across apps (verified via CGWindowList).
- **Gmail defeats AppleScript actions.** Mail reports every Gmail message, INBOX ones included, as `message id N of mailbox "[Gmail]/All Mail"`. A scripted `move` only adds a label (four Inbox messages got a Storage label this way on 2026-11-27 and stayed in the Inbox), and a scripted archive does nothing. So actions go through Mail's own menu commands.
- **AppleScript `set selected messages` is unreliable.** Setting {93276, 91878} read back as {91914, 91878}, and restoring {93276} gave {91878}. Setting `AXSelectedRows` on the message table worked exactly and restored exactly, and Mail's scripting then reported the same messages. That's why selection goes through Accessibility.
- **An app bundle, not a bare executable.** For a bare executable, the Accessibility entry kept the cdhash of the *first* build even after removing it with − and re-adding it with +. `tccutil` can't reset it either, because there's no bundle ID. A bundle with a certificate-based designated requirement (identifier plus certificate leaf) keeps its grant across rebuilds and renames, which is how the rename kept working without re-granting.
- **Ask a child process, not `AXIsProcessTrusted()`.** That call caches its answer for the life of the process, so the setup window spawns `<exe> --check-trust` each time it polls.
- **A setup window instead of exit-and-retry.** The old loop (exit 1 and let launchd relaunch every 10 s) re-showed the system prompt over and over, and gave no guidance about where to click.
- **One name, "Gmail Keys for Mail".** "GmailKeys" (the file) and "gmailkeys" (the old entry) were confusing next to each other in Settings. The bundle ID `local.gmailkeys` stays the same so existing grants survive.
- **macOS 27 renamed the row.** Privacy & Security › Accessibility is now **Device Control and Data Access**, and the sidebar's own Accessibility item is the vision and hearing pane. The docs name both.
- **`UserDefaults.standard`.** A `UserDefaults(suiteName:)` equal to the app's own bundle ID is refused.
- **Bulk Mail AppleScript reads.** Reading `name of every mailbox of a` and `name of container of every mailbox of a` replaced per-mailbox reads, which took about 10 s and hit AppleEvent timeout -1712.
