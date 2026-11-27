// GmailKeys.swift — Gmail-style single-key shortcuts for Apple Mail.
// A background helper: intercepts keys only when Mail is frontmost, you're not in a
// compose window, and the cursor isn't in a text field. Everything else passes through.
//
//   j / k  next / previous      e  archive      #  delete      !  junk
//   r reply   a reply all   f forward   c new message   s flag
//   I / U  toggle read/unread   /  search   z  undo   v  move to mailbox   ?  help
//   g i / g t / g d / g j / g #   go to Inbox / Sent / Drafts / Junk / Trash
//   ⌃⌥⌘G   turn Gmail keys on/off (works from any app)

import Cocoa
import ApplicationServices

// MARK: - Config

let mailBundleID = "com.apple.mail"
let sequenceTimeout: TimeInterval = 1.0
let syntheticTag: Int64 = 0x474D4B59   // marks events we post so we ignore them

// Virtual key codes (ANSI)
enum Key {
    static let a: CGKeyCode = 0, f: CGKeyCode = 3, g: CGKeyCode = 5, z: CGKeyCode = 6
    static let r: CGKeyCode = 15, u: CGKeyCode = 32, l: CGKeyCode = 37, j: CGKeyCode = 38
    static let n: CGKeyCode = 45, delete: CGKeyCode = 51, down: CGKeyCode = 125, up: CGKeyCode = 126
}

// MARK: - State

var enabled = true
var pendingG = false
var pendingGDeadline = Date.distantPast
var eventTap: CFMachPort?

// MARK: - Posting keys and running AppleScript

func send(_ key: CGKeyCode, _ flags: CGEventFlags = []) {
    let source = CGEventSource(stateID: .hidSystemState)
    for isDown in [true, false] {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown) else { continue }
        e.flags = flags
        e.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
        e.post(tap: .cghidEventTap)
    }
}

/// Runs AppleScript in a separate osascript process so dialogs never block the event tap.
func runAppleScript(_ source: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    let input = Pipe()
    p.standardInput = input
    do {
        try p.run()
        input.fileHandleForWriting.write(source.data(using: .utf8)!)
        input.fileHandleForWriting.closeFile()
    } catch {
        NSLog("GmailKeys: osascript failed: \(error)")
    }
}

func notify(_ text: String) {
    let safe = text.replacingOccurrences(of: "\"", with: "\\\"")
    runAppleScript("display notification \"\(safe)\" with title \"Gmail Keys\"")
}

func gotoMailbox(_ expr: String) -> () -> Void {
    return {
        runAppleScript("""
        tell application "Mail"
            activate
            set selected mailboxes of message viewer 1 to {\(expr)}
        end tell
        """)
    }
}

let moveScript = """
tell application "Mail"
    set msgs to selection
    if msgs is {} then return
    set labels to {}
    set boxes to {}
    repeat with a in accounts
        if enabled of a then
            repeat with mb in (mailboxes of a)
                set end of labels to (name of a) & " › " & (name of mb)
                set end of boxes to contents of mb
            end repeat
        end if
    end repeat
    repeat with mb in mailboxes
        set end of labels to "On My Mac › " & (name of mb)
        set end of boxes to contents of mb
    end repeat
    activate
    set pick to choose from list labels with prompt ("Move " & (count of msgs) & " message(s) to:") without multiple selections allowed
    if pick is false then return
    set p to item 1 of pick
    repeat with i from 1 to count of labels
        if item i of labels is p then
            set dest to item i of boxes
            exit repeat
        end if
    end repeat
    repeat with m in msgs
        set mailbox of m to dest
    end repeat
end tell
"""

let helpScript = """
tell application "Mail"
    activate
    display dialog "Gmail keys for Mail" & return & return & ¬
        "j / k   next / previous" & return & ¬
        "e archive    # delete    ! junk" & return & ¬
        "r reply    a reply all    f forward" & return & ¬
        "c new message    s flag" & return & ¬
        "I / U read / unread    / search    z undo" & return & ¬
        "v move to mailbox" & return & ¬
        "g i / t / d / j / #   Inbox / Sent / Drafts / Junk / Trash" & return & return & ¬
        "⌃⌥⌘G   on / off" buttons {"OK"} default button 1 with title "Gmail Keys"
end tell
"""

// MARK: - Key maps (matched on the typed character)

let keymap: [String: () -> Void] = [
    "j": { send(Key.down) },
    "k": { send(Key.up) },
    "e": { send(Key.a, [.maskControl, .maskCommand]) },     // Archive
    "#": { send(Key.delete) },                               // Delete
    "!": { send(Key.j, [.maskShift, .maskCommand]) },        // Move to Junk
    "r": { send(Key.r, .maskCommand) },                      // Reply
    "a": { send(Key.r, [.maskShift, .maskCommand]) },        // Reply All
    "f": { send(Key.f, [.maskShift, .maskCommand]) },        // Forward
    "c": { send(Key.n, .maskCommand) },                      // New Message
    "s": { send(Key.l, [.maskShift, .maskCommand]) },        // Flag
    "I": { send(Key.u, [.maskShift, .maskCommand]) },        // Read/unread toggle
    "U": { send(Key.u, [.maskShift, .maskCommand]) },
    "/": { send(Key.f, [.maskAlternate, .maskCommand]) },    // Mailbox search
    "z": { send(Key.z, .maskCommand) },                      // Undo
    "v": { runAppleScript(moveScript) },
    "?": { runAppleScript(helpScript) },
]

let gmap: [String: () -> Void] = [
    "i": gotoMailbox("inbox"),
    "t": gotoMailbox("sent mailbox"),
    "d": gotoMailbox("drafts mailbox"),
    "j": gotoMailbox("junk mailbox"),
    "#": gotoMailbox("trash mailbox"),
]

// MARK: - Accessibility helpers

func axValue(_ el: AXUIElement, _ attr: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
}

func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
    guard let v = axValue(el, attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}

func axString(_ el: AXUIElement, _ attr: String) -> String {
    return axValue(el, attr) as? String ?? ""
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    return axValue(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

/// pid of the frontmost app if it is Mail.
func frontmostMailPID() -> pid_t? {
    let system = AXUIElementCreateSystemWide()
    guard let app = axElement(system, kAXFocusedApplicationAttribute) else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(app, &pid) == .success,
          NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == mailBundleID else { return nil }
    return pid
}

let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

func focusIsText(_ app: AXUIElement) -> Bool {
    guard let f = axElement(app, kAXFocusedUIElementAttribute) else { return false }
    if textRoles.contains(axString(f, kAXRoleAttribute)) { return true }
    if axString(f, kAXSubroleAttribute) == "AXSearchField" { return true }
    if axValue(f, "AXEditableAncestor") != nil { return true }      // WebKit compose body
    return false
}

func hasSendButton(_ el: AXUIElement, depth: Int, budget: inout Int) -> Bool {
    if depth > 5 || budget <= 0 { return false }
    budget -= 1
    if axString(el, kAXRoleAttribute) == "AXButton" {
        let label = [axString(el, kAXTitleAttribute),
                     axString(el, kAXDescriptionAttribute),
                     axString(el, kAXIdentifierAttribute)].joined(separator: "|").lowercased()
        if label.contains("send") { return true }
    }
    for child in axChildren(el) where hasSendButton(child, depth: depth + 1, budget: &budget) {
        return true
    }
    return false
}

func isComposeWindow(_ app: AXUIElement) -> Bool {
    guard let win = axElement(app, kAXFocusedWindowAttribute) else { return false }
    for child in axChildren(win) where axString(child, kAXRoleAttribute) == "AXToolbar" {
        var budget = 200
        return hasSendButton(child, depth: 0, budget: &budget)
    }
    return false
}

func userIsTyping(pid: pid_t) -> Bool {
    let app = AXUIElementCreateApplication(pid)
    return focusIsText(app) || isComposeWindow(app)   // cheap check first
}

// MARK: - Event tap

func clearPending() { pendingG = false }

func handle(_ event: CGEvent) -> Bool {   // true = swallow
    if event.getIntegerValueField(.eventSourceUserData) == syntheticTag { return false }

    let flags = event.flags
    let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))

    // Global on/off: ⌃⌥⌘G
    if keyCode == Key.g && flags.contains([.maskControl, .maskAlternate, .maskCommand]) {
        enabled.toggle()
        clearPending()
        DispatchQueue.main.async { notify("Gmail keys \(enabled ? "ON" : "OFF")") }
        return true
    }

    guard enabled else { return false }
    if !flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty { clearPending(); return false }

    guard let ch = NSEvent(cgEvent: event)?.characters, !ch.isEmpty else { return false }

    if pendingG && Date() > pendingGDeadline { clearPending() }

    // Only do Accessibility checks for keys we might act on.
    let candidate = keymap[ch] != nil || ch == "g" || (pendingG && gmap[ch] != nil)
    guard candidate else { clearPending(); return false }

    guard let pid = frontmostMailPID() else { clearPending(); return false }
    if userIsTyping(pid: pid) { clearPending(); return false }

    if pendingG {
        clearPending()
        if let action = gmap[ch] { DispatchQueue.main.async(execute: action); return true }
    }

    if ch == "g" {
        pendingG = true
        pendingGDeadline = Date().addingTimeInterval(sequenceTimeout)
        return true
    }

    if let action = keymap[ch] { DispatchQueue.main.async(execute: action); return true }
    return false
}

let callback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    if type == .keyDown && handle(event) { return nil }
    return Unmanaged.passUnretained(event)
}

// MARK: - Startup

func waitForAccessibility() {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    if AXIsProcessTrustedWithOptions(opts) { return }
    // AXIsProcessTrusted() caches its answer per process, so polling never sees a
    // later grant. Exit instead; launchd's KeepAlive relaunches us and the new
    // process checks again.
    NSLog("GmailKeys: no Accessibility permission yet — exiting so launchd retries")
    Thread.sleep(forTimeInterval: 5)
    exit(1)
}

waitForAccessibility()

let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                  place: .headInsertEventTap,
                                  options: .defaultTap,
                                  eventsOfInterest: mask,
                                  callback: callback,
                                  userInfo: nil) else {
    NSLog("GmailKeys: could not create event tap (check Accessibility permission)")
    exit(1)
}
eventTap = tap
let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)
NSLog("GmailKeys: running")
CFRunLoopRun()
