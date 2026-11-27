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
func runAppleScriptCapturing(_ source: String, args: [String] = [], sourceForm: Bool = false) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = (sourceForm ? ["-ss"] : []) + ["-"] + args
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
        "x check a message, then j / k to move on (esc clears)" & return & ¬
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

let prefs = UserDefaults.standard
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
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? makeCell(id)
        let mb = shown[row]
        let text = NSMutableAttributedString(string: mb.path, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        text.append(NSAttributedString(string: "   " + mb.accountLabel, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        cell.textField?.attributedStringValue = text
        return cell
    }

    /// A standard table cell with its label centered vertically in the row.
    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

var picker: MovePicker?

// MARK: - x: check messages, Gmail style
//
// Mail has one selection and no separate cursor, so Gmail Keys keeps the
// checked list itself and shows checked + cursor as Mail's selection.
// Actions (e # ! v s I U) apply to the checked messages only.

let selectionQueue = DispatchQueue(label: "gmailkeys.selection")   // owns `checked` and `cursorRef`
var checked: [String] = []     // AppleScript references to the checked messages
var cursorRef: String?         // the message j / k are on
var checking = false           // main-thread mirror of !checked.isEmpty

// `message id` is also a property name in Mail's dictionary, so references
// are rebuilt with the raw class code to compile unambiguously.
let refPattern = try! NSRegularExpression(
    pattern: #"message id (\d+) of (mailbox "(?:[^"\\]|\\.)*"(?: of account id "[^"]+")?)"#)

func readSelection() -> [String] {
    let out = runAppleScriptCapturing(
        "tell application \"Mail\" to return selected messages of message viewer 1", sourceForm: true)
    let ns = out as NSString
    return refPattern.matches(in: out, range: NSRange(location: 0, length: ns.length)).map {
        "«class mssg» id \(ns.substring(with: $0.range(at: 1))) of \(ns.substring(with: $0.range(at: 2)))"
    }
}

func setSelection(_ refs: [String]) {
    guard !refs.isEmpty else { return }
    _ = runAppleScriptCapturing(
        "tell application \"Mail\" to set selected messages of message viewer 1 to {\(refs.joined(separator: ", "))}")
}

var subjects: [String: String] = [:]   // ref → subject, filled on selectionQueue

/// Subjects for `refs`, one Apple Event script for all of them. Blocks.
func fetchSubjects(_ refs: [String]) -> [String] {
    guard !refs.isEmpty else { return [] }
    let out = runAppleScriptCapturing("""
        tell application "Mail"
          set out to ""
          repeat with m in {\(refs.joined(separator: ", "))}
            try
              set out to out & subject of (contents of m) & linefeed
            on error
              set out to out & linefeed
            end try
          end repeat
          return out
        end tell
        """)
    var lines = out.components(separatedBy: "\n")
    while lines.count < refs.count { lines.append("") }
    return Array(lines.prefix(refs.count))
}

/// Call on selectionQueue.
func publishChecks() {
    let missing = checked.filter { subjects[$0] == nil }
    for (ref, subject) in zip(missing, fetchSubjects(missing)) { subjects[ref] = subject }
    let list = checked.map { subjects[$0].flatMap { $0.isEmpty ? nil : $0 } ?? "(no subject)" }
    if checked.isEmpty { subjects = [:] }
    DispatchQueue.main.async {
        checking = !list.isEmpty
        if list.isEmpty { checkHUD.hide() } else { checkHUD.show(list) }
    }
}

/// Call on selectionQueue.
func dropChecks() {
    checked = []
    cursorRef = nil
    publishChecks()
}

func toggleCheck() {
    selectionQueue.async {
        let sel = readSelection()
        guard !sel.isEmpty else { return }
        if !checked.isEmpty && !Set(checked).isSubset(of: Set(sel)) { checked = [] }   // selection changed under us
        if checked.isEmpty && sel.count > 1 {
            checked = sel            // a selection made with the mouse becomes the checked list
            cursorRef = sel.last
            publishChecks()
            return
        }
        guard let cur = sel.first(where: { !checked.contains($0) }) ?? cursorRef ?? sel.first else { return }
        cursorRef = cur
        if let i = checked.firstIndex(of: cur) { checked.remove(at: i) } else { checked.append(cur) }
        if checked.isEmpty { cursorRef = nil }
        publishChecks()
    }
}

/// j / k while messages are checked: move the cursor, keep the checked ones selected.
func moveCursor(_ key: CGKeyCode) {
    selectionQueue.async {
        guard !checked.isEmpty, let cur = cursorRef else { send(key); return }
        setSelection([cur])
        send(key)
        Thread.sleep(forTimeInterval: 0.08)
        let sel = readSelection()
        guard sel.count == 1, let next = sel.first else { return }
        cursorRef = next
        setSelection(checked.contains(next) ? checked : checked + [next])
    }
}

/// Runs `action` on the checked messages. `keep` leaves them checked (flag, read/unread).
func onChecked(keep: Bool = false, _ action: @escaping () -> Void) -> () -> Void {
    return {
        guard checking else { action(); return }
        selectionQueue.async {
            setSelection(checked)
            if !keep { dropChecks() }
            DispatchQueue.main.async(execute: action)
        }
    }
}

func clearChecks(restoreCursor: Bool) {
    selectionQueue.async {
        if restoreCursor, let cur = cursorRef { setSelection([cur]) }
        dropChecks()
    }
}

/// Bottom-center of Mail's window: how many are checked and their subjects.
/// Never takes clicks or focus, and hides while another app is in front.
final class CheckHUD {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 34),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    let stack = NSStackView()
    let maxRows = 6
    var subjects: [String] = []
    var follow: Timer?

    init() {
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 12
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        fx.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            stack.topAnchor.constraint(equalTo: fx.topAnchor),
            stack.bottomAnchor.constraint(equalTo: fx.bottomAnchor),
        ])
        panel.contentView = fx
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.subjects.isEmpty else { return }
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == mailBundleID {
                self.place(); self.panel.orderFrontRegardless()
            } else {
                self.panel.orderOut(nil)
            }
        }
    }

    func row(_ s: String, _ font: NSFont, _ color: NSColor = .labelColor) -> NSTextField {
        let t = NSTextField(labelWithString: s)
        t.font = font
        t.textColor = color
        t.lineBreakMode = .byTruncatingTail
        t.cell?.truncatesLastVisibleLine = true
        t.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return t
    }

    func show(_ list: [String]) {
        subjects = list
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        stack.addArrangedSubview(row("\(list.count) checked", .systemFont(ofSize: 13, weight: .semibold)))
        let shown = list.count > maxRows ? Array(list.prefix(maxRows - 1)) : list
        for s in shown { stack.addArrangedSubview(row("•  " + s, .systemFont(ofSize: 12))) }
        if shown.count < list.count {
            stack.addArrangedSubview(row("+ \(list.count - shown.count) more", .systemFont(ofSize: 12), .secondaryLabelColor))
        }
        let hints = row("e archive   # delete   v move   s flag   esc clear",
                        .systemFont(ofSize: 11), .secondaryLabelColor)
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(hints)
        place()
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == mailBundleID {
            panel.orderFrontRegardless()
        }
        if follow == nil {   // keep up if the Mail window is moved or resized
            follow = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.place() }
        }
    }

    /// Mail's focused window in Cocoa screen coordinates.
    func mailWindowFrame() -> NSRect? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: mailBundleID).first?.processIdentifier
        else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let win = axElement(app, kAXFocusedWindowAttribute) ?? axElement(app, kAXMainWindowAttribute),
              let pv = axValue(win, kAXPositionAttribute), let sv = axValue(win, kAXSizeAttribute)
        else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sv as! AXValue, .cgSize, &size)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: pos.x, y: primaryHeight - pos.y - size.height, width: size.width, height: size.height)
    }

    func place() {
        guard !subjects.isEmpty else { return }
        let area = mailWindowFrame() ?? NSScreen.main?.visibleFrame ?? .zero
        let natural = stack.fittingSize
        let width = min(max(natural.width, 280), min(620, area.width - 40))
        let frame = NSRect(x: (area.midX - width / 2).rounded(), y: (area.minY + 24).rounded(),
                           width: width, height: natural.height)
        if frame != panel.frame { panel.setFrame(frame, display: true) }
    }

    func hide() {
        subjects = []
        follow?.invalidate()
        follow = nil
        panel.orderOut(nil)
    }
}

let checkHUD = CheckHUD()

func openMovePicker() {
    if picker == nil { picker = MovePicker() }
    picker?.open()
}

// MARK: - Key maps (matched on the typed character)

let keymap: [String: () -> Void] = [
    "j": { checking ? moveCursor(Key.down) : send(Key.down) },
    "k": { checking ? moveCursor(Key.up) : send(Key.up) },
    "x": { toggleCheck() },                                  // Check / uncheck
    "e": onChecked { send(Key.a, [.maskControl, .maskCommand]) },   // Archive
    "#": onChecked { send(Key.delete) },                            // Delete
    "!": onChecked { send(Key.j, [.maskShift, .maskCommand]) },     // Move to Junk
    "r": { send(Key.r, .maskCommand) },                      // Reply
    "a": { send(Key.r, [.maskShift, .maskCommand]) },        // Reply All
    "f": { send(Key.f, [.maskShift, .maskCommand]) },        // Forward
    "c": { send(Key.n, .maskCommand) },                      // New Message
    "s": onChecked(keep: true) { send(Key.l, [.maskShift, .maskCommand]) },   // Flag
    "I": onChecked(keep: true) { send(Key.u, [.maskShift, .maskCommand]) },   // Read/unread toggle
    "U": onChecked(keep: true) { send(Key.u, [.maskShift, .maskCommand]) },
    "/": { send(Key.f, [.maskAlternate, .maskCommand]) },    // Mailbox search
    "z": { send(Key.z, .maskCommand) },                      // Undo
    "v": onChecked { openMovePicker() },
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

    let isEsc = keyCode == 53
    // Only do Accessibility checks for keys we might act on.
    let candidate = keymap[ch] != nil || ch == "g" || (pendingG && gmap[ch] != nil) || (isEsc && checking)
    guard candidate else { clearPending(); return false }

    guard let pid = frontmostMailPID() else { clearPending(); return false }
    if userIsTyping(pid: pid) { clearPending(); return false }

    if isEsc { clearChecks(restoreCursor: true); return true }

    if pendingG {
        clearPending()
        if let action = gmap[ch] {
            if checking { clearChecks(restoreCursor: false) }
            DispatchQueue.main.async(execute: action)
            return true
        }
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
    // A click in Mail replaces its selection, so it ends checking too.
    if type == .leftMouseDown && checking && !checkHUD.panel.frame.contains(NSEvent.mouseLocation),
       NSWorkspace.shared.frontmostApplication?.bundleIdentifier == mailBundleID {
        clearChecks(restoreCursor: false)
    }
    return Unmanaged.passUnretained(event)
}

// MARK: - Setup window (shown whenever Accessibility is missing)

let selfPath = Bundle.main.executablePath ?? CommandLine.arguments[0]
let accessibilityPane = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
let automationPane = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation"

/// AXIsProcessTrusted() caches its answer for the life of a process, so ask a fresh child.
func trustedNow() -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: selfPath)
    p.arguments = ["--check-trust"]
    do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
}

enum MailPermission { case allowed, denied, notAsked, mailNotRunning }

/// Blocks while macOS shows its prompt, so call it off the main thread when `ask` is true.
func mailPermission(ask: Bool) -> MailPermission {
    let target = NSAppleEventDescriptor(bundleIdentifier: mailBundleID)
    switch AEDeterminePermissionToAutomateTarget(target.aeDesc!, typeWildCard, typeWildCard, ask) {
    case noErr: return .allowed
    case OSStatus(errAEEventNotPermitted): return .denied
    case OSStatus(procNotFound): return .mailNotRunning
    default: return .notAsked
    }
}

/// Replaces this process with a fresh copy of itself, which then sees the new permission.
func relaunch() -> Never {
    var args: [UnsafeMutablePointer<CChar>?] = [strdup(selfPath), nil]
    execv(selfPath, &args)
    exit(1)   // launchd restarts us after a failure exit
}

func label(_ text: String, size: CGFloat = 13, bold: Bool = false, secondary: Bool = false) -> NSTextField {
    let t = NSTextField(wrappingLabelWithString: text)
    t.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
    if secondary { t.textColor = .secondaryLabelColor }
    t.preferredMaxLayoutWidth = 440
    t.isSelectable = false
    return t
}

final class SetupController: NSObject, NSWindowDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    let axStatus = label("", secondary: true)
    let mailStatus = label("", secondary: true)
    lazy var settingsButton = NSButton(title: "Open System Settings", target: self, action: #selector(openAccessibility))
    lazy var finderButton = NSButton(title: "Show App in Finder", target: self, action: #selector(showInFinder))
    lazy var mailButton = NSButton(title: "Allow Control of Mail", target: self, action: #selector(allowMail))
    lazy var doneButton = NSButton(title: "Start Gmail Keys", target: self, action: #selector(done))
    var axOK = false
    var askedSystem = false
    var askingMail = false

    func show() {
        window.title = "Set Up Gmail Keys for Mail"
        window.isReleasedWhenClosed = false
        window.delegate = self

        doneButton.keyEquivalent = "\r"
        doneButton.isEnabled = false

        func step(_ n: String, _ title: String, _ body: String, _ buttons: [NSView], _ status: NSTextField) -> NSStackView {
            let row = NSStackView(views: buttons + [status])
            row.spacing = 8
            let s = NSStackView(views: [label("\(n)  \(title)", bold: true), label(body), row])
            s.orientation = .vertical
            s.alignment = .leading
            s.spacing = 6
            return s
        }

        let stack = NSStackView(views: [
            label("Gmail Keys needs two permissions before its shortcuts work in Mail.", size: 13),
            step("1", "Let Gmail Keys see your keystrokes",
                 "In System Settings, click Privacy & Security, then Device Control and Data Access "
                 + "(called Accessibility on older macOS), and turn on Gmail Keys for Mail. If it isn't in the list, "
                 + "click + and choose Gmail Keys for Mail from the Applications folder in your home folder, "
                 + "or drag it in from Finder.",
                 [settingsButton, finderButton], axStatus),
            step("2", "Let Gmail Keys control Mail",
                 "Used by v (move to mailbox) and g (go to a mailbox). Click the button and choose Allow.",
                 [mailButton], mailStatus),
            label("When both are done, click Start. Then in Mail, press ? to see every shortcut. "
                  + "⌃⌥⌘G turns Gmail Keys off and on.", secondary: true),
            doneButton,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        stack.setCustomSpacing(10, after: stack.views[0])
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 500),
        ])

        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        poll()
    }

    func poll() {
        DispatchQueue.global(qos: .userInitiated).async {
            let ax = trustedNow()
            let mail = mailPermission(ask: false)
            DispatchQueue.main.async {
                guard self.window.isVisible else { return }
                self.update(ax: ax, mail: mail)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.poll() }
            }
        }
    }

    func update(ax: Bool, mail: MailPermission) {
        axOK = ax
        axStatus.stringValue = ax ? "✓ Done" : "Waiting…"
        axStatus.textColor = ax ? .systemGreen : .secondaryLabelColor
        settingsButton.isHidden = ax
        finderButton.isHidden = ax
        doneButton.isEnabled = ax
        if askingMail { return }
        switch mail {
        case .allowed:
            mailStatus.stringValue = "✓ Done"; mailStatus.textColor = .systemGreen; mailButton.isHidden = true
        case .denied:
            mailStatus.stringValue = "Turned off. Turn it on in Privacy & Security › Automation › Gmail Keys for Mail."
            mailStatus.textColor = .secondaryLabelColor
            mailButton.title = "Open Automation Settings"; mailButton.isHidden = false
        case .notAsked, .mailNotRunning:
            mailStatus.stringValue = ""; mailButton.isHidden = false
        }
    }

    @objc func openAccessibility() {
        // The system prompt adds Gmail Keys to the list and links to the right page.
        // After that, open the page directly.
        if !askedSystem {
            askedSystem = true
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        } else if let url = URL(string: accessibilityPane) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func showInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    @objc func allowMail() {
        if mailButton.title == "Open Automation Settings" {
            if let url = URL(string: automationPane) { NSWorkspace.shared.open(url) }
            return
        }
        askingMail = true
        mailStatus.stringValue = "Opening Mail…"
        let ask = {
            DispatchQueue.global(qos: .userInitiated).async {
                let result = mailPermission(ask: true)
                DispatchQueue.main.async {
                    self.askingMail = false
                    self.update(ax: self.axOK, mail: result)
                    NSApp.activate(ignoringOtherApps: true)
                    self.window.makeKeyAndOrderFront(nil)
                }
            }
        }
        if mailPermission(ask: false) == .mailNotRunning,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: mailBundleID) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: ask)
            }
        } else {
            ask()
        }
    }

    @objc func done() { window.close() }

    func windowWillClose(_ notification: Notification) {
        if axOK {
            NSLog("GmailKeys: set up, restarting")
            relaunch()
        }
        NSLog("GmailKeys: setup closed without Accessibility; quitting until next login")
        exit(0)   // a clean exit: launchd leaves us stopped
    }
}

var setup: SetupController?

// MARK: - Startup

if CommandLine.arguments.contains("--check-trust") { exit(AXIsProcessTrusted() ? 0 : 1) }

// Opened from Finder rather than by the login agent: hand off to the agent so
// only one copy ever runs. It restarts and shows setup again if needed.
if ProcessInfo.processInfo.environment["GMAILKEYS_AGENT"] == nil {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["kickstart", "-k", "gui/\(getuid())/local.gmailkeys"]
    p.standardError = FileHandle.nullDevice
    if (try? p.run()) != nil {
        p.waitUntilExit()
        if p.terminationStatus == 0 { exit(0) }
    }
    // No agent installed: run here.
}

/// Opening GmailKeys.app while it's already running lands here.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if setup == nil { notify("Gmail Keys is running. In Mail, press ? to see the shortcuts.") }
        return true
    }
}

let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.accessory)   // no Dock icon, but can show windows

func startEventTap() -> Bool {
    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                      place: .headInsertEventTap,
                                      options: .defaultTap,
                                      eventsOfInterest: mask,
                                      callback: callback,
                                      userInfo: nil) else { return false }
    eventTap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
}

if AXIsProcessTrusted() && startEventTap() {
    NSLog("GmailKeys: running")
} else {
    NSLog("GmailKeys: no Accessibility permission, showing setup")
    setup = SetupController()
    setup?.show()
}
app.run()
