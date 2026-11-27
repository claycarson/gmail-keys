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

/// Runs AppleScript with arguments (read by `on run argv`) and returns its output.
/// Blocks, so call it off the main thread.
func runAppleScriptCapturing(_ source: String, args: [String] = []) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-"] + args
    let input = Pipe(), output = Pipe()
    p.standardInput = input
    p.standardOutput = output
    do {
        try p.run()
        input.fileHandleForWriting.write(source.data(using: .utf8)!)
        input.fileHandleForWriting.closeFile()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    } catch {
        NSLog("GmailKeys: osascript failed: \(error)")
        return ""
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

func activateMail() {
    NSRunningApplication.runningApplications(withBundleIdentifier: mailBundleID).first?.activate()
}

let helpScript = """
tell application "Mail"
    activate
    display dialog "Gmail keys for Mail" & return & return & ¬
        "j / k   next / previous" & return & ¬
        "e archive    # delete    ! junk" & return & ¬
        "r reply    a reply all    f forward" & return & ¬
        "c new message    s flag" & return & ¬
        "I / U read / unread    / search    z undo" & return & ¬
        "v move to mailbox (type to filter)" & return & ¬
        "g i / t / d / j / #   Inbox / Sent / Drafts / Junk / Trash" & return & return & ¬
        "⌃⌥⌘G   on / off" buttons {"OK"} default button 1 with title "Gmail Keys"
end tell
"""

// MARK: - Mailbox list (fetched in bulk, cached)

struct Mailbox {
    let account: String   // "" = On My Mac
    let index: Int        // position in `every mailbox of account`, used to move
    let name: String
    let path: String      // "Parent/Name" for nested mailboxes
    var accountLabel: String { account.isEmpty ? "On My Mac" : account }
    var key: String { accountLabel + "\t" + path }
    var search: String { (path + " " + accountLabel).lowercased() }
}

// Bulk property reads: two Apple Events per account instead of two per mailbox.
let listScript = """
tell application "Mail"
    set out to ""
    repeat with a in (every account whose enabled is true)
        set an to name of a
        try
            set ns to name of every mailbox of a
            set cs to name of container of every mailbox of a
            repeat with i from 1 to count of ns
                set out to out & an & tab & i & tab & (item i of cs) & tab & (item i of ns) & linefeed
            end repeat
        end try
    end repeat
    try
        set ns to name of every mailbox
        repeat with i from 1 to count of ns
            set out to out & "" & tab & i & tab & "" & tab & (item i of ns) & linefeed
        end repeat
    end try
    return out
end tell
"""

let moveScript = """
on run argv
    set acc to item 1 of argv
    set idx to (item 2 of argv) as integer
    set expected to item 3 of argv
    tell application "Mail"
        set msgs to selection
        if msgs is {} then return "none"
        if acc is "" then
            set dest to mailbox idx
        else
            set dest to mailbox idx of account acc
        end if
        if name of dest is not expected then return "stale"
        repeat with m in msgs
            move m to dest
        end repeat
        return "ok"
    end tell
end run
"""

var mailboxCache: [Mailbox] = []
var fetchingMailboxes = false

func parseMailboxes(_ text: String) -> [Mailbox] {
    var result: [Mailbox] = []
    for line in text.split(separator: "\n") {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4, let idx = Int(f[1]) else { continue }
        let (account, parent, name) = (f[0], f[2], f[3])
        if name == "Outbox" { continue }
        let path = (parent.isEmpty || parent == account || parent == "missing value") ? name : parent + "/" + name
        result.append(Mailbox(account: account, index: idx, name: name, path: path))
    }
    return result
}

/// Refreshes the cache in the background; `then` runs on the main thread.
func refreshMailboxes(then: (() -> Void)? = nil) {
    if fetchingMailboxes { return }
    fetchingMailboxes = true
    DispatchQueue.global(qos: .userInitiated).async {
        let list = parseMailboxes(runAppleScriptCapturing(listScript))
        DispatchQueue.main.async {
            fetchingMailboxes = false
            if !list.isEmpty { mailboxCache = list }
            then?()
        }
    }
}

let prefs = UserDefaults(suiteName: "local.gmailkeys")!
var recentMailboxes: [String] {
    get { prefs.stringArray(forKey: "recentMailboxes") ?? [] }
    set { prefs.set(Array(newValue.prefix(20)), forKey: "recentMailboxes") }
}

// MARK: - Move picker (type to filter)

final class PickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class MovePicker: NSObject, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    let panel = PickerPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 380),
                            styleMask: [.titled, .closable, .fullSizeContentView],
                            backing: .buffered, defer: true)
    let field = NSSearchField()
    let table = NSTableView()
    let status = NSTextField(labelWithString: "")
    var shown: [Mailbox] = []
    var committing = false

    var isOpen: Bool { panel.isVisible }

    override init() {
        super.init()
        panel.title = "Move to Mailbox"
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self

        field.placeholderString = "Move to…"
        field.font = .systemFont(ofSize: 15)
        field.delegate = self
        field.sendsSearchStringImmediately = true

        let column = NSTableColumn(identifier: .init("mailbox"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 26
        table.style = .inset
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(commitSelected)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let stack = NSStackView(views: [field, scroll, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 32, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = panel.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            field.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
        ])
    }

    func open() {
        committing = false
        field.stringValue = ""
        refilter()
        if mailboxCache.isEmpty { status.stringValue = "Loading mailboxes…" }
        if let screen = NSScreen.main {
            let f = screen.visibleFrame, s = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: f.midX - s.width / 2, y: f.midY - s.height / 2 + f.height / 8))
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        // Always refresh, so new or renamed mailboxes show up next time (or now, if empty).
        refreshMailboxes { [weak self] in
            guard let self, self.isOpen else { return }
            self.refilter()
        }
    }

    func close(returnToMail: Bool) {
        panel.orderOut(nil)
        if returnToMail { activateMail() }
    }

    func refilter() {
        let tokens = field.stringValue.lowercased().split(separator: " ").map(String.init)
        let recent = recentMailboxes
        let matches = mailboxCache.enumerated().filter { _, mb in
            tokens.allSatisfy { mb.search.contains($0) }
        }
        func rank(_ mb: Mailbox) -> (Int, Int) {
            let prefix = tokens.first.map { mb.name.lowercased().hasPrefix($0) } ?? true
            return (prefix ? 0 : 1, recent.firstIndex(of: mb.key) ?? Int.max)
        }
        shown = matches.sorted { a, b in
            let ra = rank(a.element), rb = rank(b.element)
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
        table.reloadData()
        if !shown.isEmpty {
            table.selectRowIndexes([0], byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
        if !mailboxCache.isEmpty {
            status.stringValue = shown.isEmpty ? "No matching mailbox" : "↑↓ choose   ↩ move   esc cancel"
        }
    }

    @objc func commitSelected() {
        let row = table.selectedRow
        guard row >= 0, row < shown.count else { NSSound.beep(); return }
        let mb = shown[row]
        committing = true
        recentMailboxes = [mb.key] + recentMailboxes.filter { $0 != mb.key }
        close(returnToMail: true)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = runAppleScriptCapturing(moveScript, args: [mb.account, String(mb.index), mb.name])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                switch result {
                case "ok": break
                case "none": notify("No message selected")
                case "stale":
                    refreshMailboxes()
                    notify("Mailboxes changed. Press v again.")
                default:
                    notify("Couldn't move the message")
                }
            }
        }
    }

    func moveSelection(_ delta: Int) {
        guard !shown.isEmpty else { return }
        let row = max(0, min(shown.count - 1, table.selectedRow + delta))
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    // Search field: typing filters; arrows, Return and Esc drive the list.
    func controlTextDidChange(_ obj: Notification) { refilter() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): moveSelection(1)
        case #selector(NSResponder.moveUp(_:)): moveSelection(-1)
        case #selector(NSResponder.insertNewline(_:)): commitSelected()
        case #selector(NSResponder.cancelOperation(_:)): close(returnToMail: true)
        default: return false
        }
        return true
    }

    func windowDidResignKey(_ notification: Notification) {
        if isOpen && !committing { close(returnToMail: false) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let label = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField)
            ?? { let t = NSTextField(labelWithString: ""); t.identifier = id; t.lineBreakMode = .byTruncatingMiddle; return t }()
        let mb = shown[row]
        let text = NSMutableAttributedString(string: mb.path, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        text.append(NSAttributedString(string: "   " + mb.accountLabel, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        label.attributedStringValue = text
        return label
    }
}

var picker: MovePicker?

func openMovePicker() {
    if picker == nil { picker = MovePicker() }
    picker?.open()
}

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
    "v": { openMovePicker() },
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
    if picker?.isOpen == true { return false }   // typing in the move picker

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
    // Show the system prompt once per build, not on every launchd relaunch.
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let built = ((try? FileManager.default.attributesOfItem(atPath: exe)[.modificationDate]) as? Date)?
        .timeIntervalSince1970 ?? 0
    let prefs = UserDefaults(suiteName: "local.gmailkeys")!
    let shouldPrompt = prefs.double(forKey: "promptedForBuild") != built
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: shouldPrompt] as CFDictionary
    if AXIsProcessTrustedWithOptions(opts) { return }
    if shouldPrompt { prefs.set(built, forKey: "promptedForBuild") }
    // AXIsProcessTrusted() caches its answer per process, so polling never sees a
    // later grant. Exit instead; launchd's KeepAlive relaunches us and the new
    // process checks again.
    NSLog("GmailKeys: no Accessibility permission yet — exiting so launchd retries")
    Thread.sleep(forTimeInterval: 5)
    exit(1)
}

waitForAccessibility()

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // no Dock icon, but can show the move picker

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
CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)
NSLog("GmailKeys: running")
app.run()
