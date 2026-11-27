# Plan: install without Terminal

Status: planned, waiting on the paid Apple Developer Program. Nothing here is built yet.

## Goal

A person downloads a zip from GitHub Releases, drags **Gmail Keys for Mail** into Applications, opens it, and follows the setup window. No Terminal, no developer tools, no Open Anyway. Uninstalling is a button, or dragging the app to the Trash.

Building from source with `install.sh` stays for anyone changing the code.

## 0. One-time account setup (not per project)

1. Join the Apple Developer Program as an individual ($99/year). Approval can take a day or two.
2. In Xcode › Settings › Accounts, select the team, click **Manage Certificates**, click **+**, and pick **Developer ID Application**. That certificate signs every Mac app distributed outside the App Store, for all projects.
3. Make an app-specific password at account.apple.com (Sign-In and Security › App-Specific Passwords), then save the notary login in the keychain once:
   ```
   xcrun notarytool store-credentials notary --apple-id <apple id> --team-id <team id>
   ```
   Every project's release script then uses `--keychain-profile notary`, and no password lives in a repo.
4. Back up the Developer ID certificate and its private key (export a .p12 into 1Password). If the key is lost, a new certificate has a new identity, and every user re-grants permissions once.

The same membership also lifts the free account's iOS limits: apps signed for 7 days, and at most 3 on a device.

## 1. App changes

**Signing for notarization.**
- Sign with `--options runtime --timestamp`. Notarization requires the hardened runtime.
- Add an entitlements file with `com.apple.security.automation.apple-events`. Without it, the hardened runtime blocks the AppleScript calls (`g`, `I`/`U`, `v`'s mailbox list, gray flags).
- No sandbox: a sandboxed app can't install an event tap that swallows keys.

**Start at login with the system's mechanism, not `install.sh`.**
- Embed the existing agent plist at `Contents/Library/LaunchAgents/local.gmailkeys.plist`, and register it with `SMAppService.agent(plistName:)` (macOS 13+) when the user clicks Start. Use the agent version rather than `SMAppService.mainApp` because it keeps launchd's `KeepAlive` restart after a crash.
- It shows in System Settings › General › Login Items like any app, and macOS shows its usual "added items that can run in the background" notice.
- `install.sh` then only builds, signs and copies the app, then opens it, so both install paths run the same login code. The `GMAILKEYS_AGENT` env var stays in the plist.

**A status window instead of the "already running" notification.** Opening the app while it's running shows a small window with:
- on/off (same as `⌃⌥⌘G`)
- the version, plus "Update available" when there is one
- **Uninstall…**: unregisters the login item, resets its permissions (`tccutil reset Accessibility` and `AppleEvents` for the bundle ID, which works without admin), puts back any temporary gray flags, moves the app to the Trash and quits
- **Quit**

Dragging the app to the Trash also works. macOS drops the login item, and the permission rows stay in Settings until removed with −.

**Universal binary.** Build for `arm64` and `x86_64` (two `swiftc -target` runs and `lipo -create`) so Intel Macs work. The minimum stays macOS 13.

**Version.** `CFBundleShortVersionString` comes from the git tag (`v1.2.0` → `1.2.0`), and `CFBundleVersion` from the commit count.

**Moving from the `install.sh` layout.** At launch, if `~/Library/LaunchAgents/local.gmailkeys.plist` exists outside the bundle, boot it out and delete it, and delete `~/Applications/Gmail Keys for Mail.app` if this copy is somewhere else. Existing users re-grant permissions once, because the signature changes from Apple Development to Developer ID. That's unavoidable.

## 2. Release script

`scripts/release.sh 1.2.0`, run locally because the certificate is in the keychain:

1. Fail unless the tree is clean and on `main`.
2. Build the universal binary and assemble the bundle (shared with `install.sh`).
3. `codesign --force --options runtime --timestamp --entitlements GmailKeys.entitlements --sign "Developer ID Application: …"`
4. `ditto -c -k --keepParent "Gmail Keys for Mail.app" GmailKeys.zip`
5. `xcrun notarytool submit GmailKeys.zip --keychain-profile notary --wait` (usually a few minutes; on failure, print `notarytool log`)
6. `xcrun stapler staple` the app, then zip it again, so it opens offline too.
7. Check: `spctl -a -vv` says "Notarized Developer ID", and `codesign --verify --strict` passes.
8. Tag `v1.2.0`, push, and `gh release create v1.2.0 "Gmail Keys for Mail.zip"` with notes.

A zip, not a DMG. A DMG adds a drag-to-Applications window but needs its own signing and notarizing, and a zip is enough for one app.

CI (GitHub Actions) can come later. It means exporting the certificate to repo secrets, which isn't worth it for occasional releases.

Once a second project needs releases, steps 3–7 move to a shared script, for example in `design-kit/tools/` or its own `release-tools` repo.

## 3. Updates

First version: once a day, the app asks GitHub for `releases/latest` (one unauthenticated request; GitHub allows 60 an hour per IP). If the tag is newer, it posts one notification ("Gmail Keys 1.3.0 is available"). The notification and the status window open the release page, and the person replaces the app.

Later, if replacing the app by hand gets annoying: Sparkle (the standard Mac framework for in-app updates, with signed update feeds). It's third-party but common in Mac apps, and its UI is native.

## 4. README

- **Install** becomes: download the zip from Releases, drag the app into Applications, open it, follow the setup window. Plus screenshots of the two permission steps.
- **Updating:** download the new version and replace the app. The permissions carry over.
- **Uninstall:** open the app, then click **Uninstall…**.
- The current Terminal steps move to **Build from source**, near How it works.

## 5. Testing before the first release

- A fresh standard user account on this Mac (System Settings › Users & Groups). Download the release in Safari, so it gets the quarantine flag, then run the whole flow: Gatekeeper prompt, setup window, both permissions, Start, log out and in, and Uninstall. This is also the first time anyone has watched the setup window from scratch.
- Update path: install 1.0.0, release 1.0.1, replace the app, and check that the permissions carried over.
- Migration path: on this account, with the `install.sh` copy, run the release build and check that the old LaunchAgent is gone and only one copy runs.
- An Intel Mac, if one is around. Otherwise check `lipo -archs`.

## 6. The machine-setup repo

`macintosh/setup.sh` downloads the latest release (`gh release download -R claycarson/gmail-keys`), unzips it into `/Applications` and opens it, instead of cloning and building. Your Macs then run the same build everyone else gets.

## Calls to make

- **Bundle ID.** `local.gmailkeys` works with notarization. Changing it (for example to `io.github.claycarson.gmailkeys`) is free now, because the signature change already forces a re-grant, but it costs a second re-grant later. Recommendation: change it in the same release as the signature.
- **Install location.** `/Applications` (where people drag apps; permissions follow the signature, not the path) versus the current `~/Applications`. Recommendation: `/Applications`.
- **Update check.** The once-a-day GitHub check above, or none at all, with the README saying to check Releases.

## Order of work

1. Join the program, then do the account setup in section 0.
2. Entitlements plus hardened-runtime signing in `install.sh`. Confirm everything still works locally, especially AppleScript under the hardened runtime.
3. `SMAppService` login, the status window and Uninstall, and the migration from the old layout.
4. `scripts/release.sh` and a 1.0.0-beta release. Test it per section 5.
5. README rewrite, the update check, and the `setup.sh` switch.
