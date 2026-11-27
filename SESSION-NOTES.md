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
- `x` checks messages, Gmail style. Redesigned after Clay's screen recording on 2026-11-27 showed the first version (which kept checked + cursor as Mail's selection and rewrote it on every j/k) skipping rows and dropping the checked highlight.
  - Now Mail's selection is never touched until an action. `checks: [Check]` (refs + subject) lives on `selectionQueue`; `j`/`k` are plain arrows.
  - `x` reads the selection: if it overlaps a checked row, uncheck it; otherwise add it as one row. A collapsed conversation returns several refs (Gmail copies in `[Gmail]/All Mail`), so a row is a group of refs.
  - `onChecked`: set selection to all checked refs, read back, act only if the sets match (otherwise notify, do nothing). `s`, `I`, `U` keep the checks.
  - `v` with checks bypasses the selection: the picker gets `refs`, and `moveScript(_:)` moves that list directly. Reason: on 2026-11-27 every selection-based action logged "couldn't select the checked messages" (setting a different selection didn't read back equal). `onChecked` now retries the readback 5×0.1 s and logs wanted/got, so check `/tmp/gmailkeys.log` for what Mail returns. If it still fails, do e/#/s/I/U by reference too (delete m, flagged status, read status; archive is the hard one).
  - Esc and `g` navigation clear. Clicks no longer clear, and the tap is keyDown only again.
  - `CheckHUD`: non-activating panel at the bottom center of Mail's focused window (AX position/size, re-placed every 0.5 s), "N checked", up to 5 subjects then "+ N more", hint line; hides when another app activates. Corners come from `NSVisualEffectView.maskImage` (a stretchable rounded rect), which also shapes the window shadow; a layer cornerRadius left square shadow corners.
- Opening the app from Finder runs `launchctl kickstart -k gui/<uid>/local.gmailkeys` and exits, so only one copy ever runs. If it's already running, reopening it shows a "running" notification.
- The README covers a step-by-step install that matches the setup window, plus updating, uninstall and troubleshooting.
- The machine-setup repo (`~/Documents/Repositories/macintosh`) clones the repo and runs `install.sh` from its `setup.sh`, and its README points at the setup window. Both are pushed.

## What's next

- Hand-test the redesigned `x`: `x`, `j`, `x`, `e` should archive exactly the two checked rows. Untested: selecting a DIFFERENT set of messages by script (only the same-selection round-trip was verified), so watch for the "Couldn't select" notification.
- Run the full new-user flow once and watch the setup window end to end. It has never been seen on screen, because the permission was already granted on the dev Mac.
  ```
  ~/Documents/Repositories/gmail-keys/install.sh uninstall
  ```
  ```
  ~/Documents/Repositories/gmail-keys/install.sh
  ```
- On the dev Mac, remove the stale lowercase `gmailkeys` row (and any `GmailKeys` row) from Privacy & Security › Device Control and Data Access with **−**.
- Untested: the ad-hoc-signed path, meaning a Mac without an Apple Development or Developer ID certificate. There, `install.sh` resets the Accessibility grant on every update.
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
- **Why not System Events or Accessibility for selection.** System Events couldn't see Mail's windows from the shell (-1719), and Mail's `selected messages` property can be both read and set.
- **An app bundle, not a bare executable.** For a bare executable, the Accessibility entry kept the cdhash of the *first* build even after removing it with − and re-adding it with +. `tccutil` can't reset it either, because there's no bundle ID. A bundle with a certificate-based designated requirement (identifier plus certificate leaf) keeps its grant across rebuilds and renames, which is how the rename kept working without re-granting.
- **Ask a child process, not `AXIsProcessTrusted()`.** That call caches its answer for the life of the process, so the setup window spawns `<exe> --check-trust` each time it polls.
- **A setup window instead of exit-and-retry.** The old loop (exit 1 and let launchd relaunch every 10 s) re-showed the system prompt over and over, and gave no guidance about where to click.
- **One name, "Gmail Keys for Mail".** "GmailKeys" (the file) and "gmailkeys" (the old entry) were confusing next to each other in Settings. The bundle ID `local.gmailkeys` stays the same so existing grants survive.
- **macOS 27 renamed the row.** Privacy & Security › Accessibility is now **Device Control and Data Access**, and the sidebar's own Accessibility item is the vision and hearing pane. The docs name both.
- **`UserDefaults.standard`.** A `UserDefaults(suiteName:)` equal to the app's own bundle ID is refused.
- **Bulk Mail AppleScript reads.** Reading `name of every mailbox of a` and `name of container of every mailbox of a` replaced per-mailbox reads, which took about 10 s and hit AppleEvent timeout -1712.
