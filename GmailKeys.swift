// GmailKeys.swift — Gmail-style single-key shortcuts for Apple Mail.
// A background helper: intercepts keys only when Mail is frontmost, you're not in a
// compose window, and the cursor isn't in a text field. Everything else passes through.
//
//   j / k  next / previous      e  archive      #  delete      !  junk
//   r reply   a reply all   f forward   c new message   s flag
//   I / U  mark read / unread   /  search   z  undo   v  move to mailbox   ?  help
//   g i / g t / g d / g j / g #   go to Inbox / Sent / Drafts / Junk / Trash
//   ⌃⌥⌘G   turn Gmail keys on/off (works from any app)

import Cocoa
import ApplicationServices
import OSAKit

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

/// Runs AppleScript in a separate osascript process. Only for scripts that can
/// block (dialogs, notifications); everything else goes through `runScript`.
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

/// In-process AppleScript: compiled once and cached, run on one serial queue
/// (NSAppleScript isn't thread-safe). About 10× faster than spawning osascript.
let scriptQueue = DispatchQueue(label: "gmailkeys.applescript", qos: .userInitiated)
var compiledScripts: [String: NSAppleScript] = [:]   // owned by scriptQueue

/// Runs `source` and returns its result as text. Blocks; call off the main thread
/// or use `runScriptAsync`.
@discardableResult
func runScript(_ source: String, cache: Bool = true) -> String {
    scriptQueue.sync {
        let script: NSAppleScript
        if let cached = compiledScripts[source] {
            script = cached
        } else {
            guard let s = NSAppleScript(source: source) else { return "" }
            var err: NSDictionary?
            if !s.compileAndReturnError(&err) {
                NSLog("GmailKeys: AppleScript didn't compile: \(err ?? [:])")
                return ""
            }
            if cache { compiledScripts[source] = s }
            script = s
        }
        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        if let err { NSLog("GmailKeys: AppleScript failed: \(err)") }
        return result.stringValue ?? ""
    }
}

/// Runs `source` and returns AppleScript's display form, the text `osascript -ss`
/// prints. Unlike `stringValue`, that keeps message references as text.
func runScriptDisplay(_ source: String) -> String {
    scriptQueue.sync {
        var err: NSDictionary?
        var out: NSAttributedString?
        _ = OSAScript(source: source).executeAndReturnDisplayValue(&out, error: &err)
        if let err { NSLog("GmailKeys: AppleScript failed: \(err)") }
        return out?.string ?? ""
    }
}

func runScriptAsync(_ source: String) {
    DispatchQueue.global(qos: .userInitiated).async { runScript(source) }
}

func notify(_ text: String) {
    let safe = text.replacingOccurrences(of: "\"", with: "\\\"")
    runAppleScript("display notification \"\(safe)\" with title \"Gmail Keys\"")
}

func gotoMailbox(_ expr: String) -> () -> Void {
    return {
        runScriptAsync("""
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
        "I mark read    U mark unread    / search    z undo" & return & ¬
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
        let list = parseMailboxes(runScript(listScript))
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
    var movesChecked = false   // move the checked messages instead of Mail's highlight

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
        let checkedOnly = movesChecked
        selectionQueue.async {
            if checkedOnly {
                guard selectChecked() else { return }
                finishChecks()
            }
            // Mail's own Move to menu: on Gmail a scripted move only adds a label.
            let ok = pressMoveMenu(mb)
            if !ok { NSLog("GmailKeys: no Move to menu item for \(mb.key)") }
            DispatchQueue.main.async {
                if !ok { notify("Couldn't find \(mb.path) in Mail's Move to menu.") }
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
// Gmail Keys keeps the checked list itself and shows it in a panel over Mail's
// window. Mail's highlight is left alone, so j / k stay plain arrow keys.
//
// An action on checked messages highlights exactly those rows through
// Accessibility (Mail's message list is the table "Mail.messageList"), checks
// the highlight, then uses Mail's own command. Two things that don't work, so
// don't go back to them: AppleScript `set selected messages` highlights the
// wrong rows in All Inboxes, and AppleScript actions see every Gmail message
// as its All Mail copy, so a scripted move or archive only adds a label.

/// One checked row of Mail's list. A conversation is one row; `refs` are its
/// messages as AppleScript references.
struct Check { let key: String; let subject: String; var refs: [String] = [] }

let selectionQueue = DispatchQueue(label: "gmailkeys.selection")   // owns `checks`
var checks: [Check] = []
var checking = false           // main-thread mirror of !checks.isEmpty

// MARK: Gray flags on checked messages
//
// Checked messages get Mail's gray flag so they stand out in the list. For Gmail
// that's a star while they're checked (Clay OK'd it, 2026-11-27). `flagWas`
// remembers each message's own flag (-1 none, else Mail's flag index) and is
// saved, so a crash is cleaned up at the next launch.

let grayFlag = 6
var flagWas: [String: Int] = (prefs.dictionary(forKey: "flagWas") as? [String: Int]) ?? [:]   // selectionQueue

func saveFlagWas() { prefs.set(flagWas, forKey: "flagWas") }

/// Base subject for matching a message to its conversation row.
func baseSubject(_ s: String) -> String {
    var t = s.trimmingCharacters(in: .whitespaces).lowercased()
    while let r = t.range(of: #"^(re|fwd|fw|aw|sv)\s*:\s*"#, options: .regularExpression) { t.removeSubrange(r) }
    return t
}

/// The messages Mail has highlighted: reference, own flag, subject.
func readSelectedMessages() -> [(ref: String, flag: Int, subject: String)] {
    let text = runScriptDisplay("""
        tell application "Mail"
          set out to {}
          repeat with m in (get selected messages of message viewer 1)
            set f to -1
            if flagged status of m then set f to flag index of m
            set end of out to {contents of m, f, subject of m}
          end repeat
          return out
        end tell
        """)
    let q = #""((?:[^"\\]|\\.)*)""#
    let pattern = #"\{message id (\d+) of mailbox "# + q + #" of account id "# + q + #"(?: of application "Mail")?, (-?\d+), "# + q + #"\}"#
    guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
        let g = { (i: Int) in ns.substring(with: m.range(at: i)) }
        let ref = "«class mssg» id \(g(1)) of mailbox \"\(g(2))\" of account id \"\(g(3))\""
        let subject = g(5).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        return (ref, Int(g(4)) ?? -1, subject)
    }
}

/// Sets each reference's flag (-1 clears it). One script, errors skipped per message.
func setFlags(_ flags: [(String, Int)]) {
    guard !flags.isEmpty else { return }
    let lines = flags.map { ref, f in
        f < 0 ? "try\n set flagged status of (\(ref)) to false\nend try"
              : "try\n set flag index of (\(ref)) to \(f)\nend try"
    }
    runScript("tell application \"Mail\"\n" + lines.joined(separator: "\n") + "\nend tell", cache: false)
}

/// Puts back the own flags of `refs` and forgets them.
func restoreFlags(_ refs: [String]) {
    let pairs = refs.compactMap { r in flagWas[r].map { (r, $0) } }
    setFlags(pairs)
    for r in refs { flagWas[r] = nil }
    saveFlagWas()
}

/// After a crash or quit with messages checked.
func restoreLeftoverFlags() {
    selectionQueue.async {
        guard !flagWas.isEmpty else { return }
        NSLog("GmailKeys: restoring \(flagWas.count) flags left from last run")
        restoreFlags(Array(flagWas.keys))
    }
}

func mailAXApp() -> AXUIElement? {
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: mailBundleID)
        .first?.processIdentifier else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    return app
}

var cachedList: AXUIElement?   // owned by selectionQueue

/// Mail's message list in its main window. Cached while it stays in that window.
func messageList() -> AXUIElement? {
    guard let app = mailAXApp(),
          let win = axElement(app, kAXMainWindowAttribute) ?? axElement(app, kAXFocusedWindowAttribute)
    else { return nil }
    if let t = cachedList, let w = axElement(t, kAXWindowAttribute), CFEqual(w, win) { return t }
    func find(_ e: AXUIElement, _ depth: Int) -> AXUIElement? {
        if axString(e, "AXIdentifier") == "Mail.messageList" { return e }
        guard depth < 16 else { return nil }
        for k in axChildren(e) { if let f = find(k, depth + 1) { return f } }
        return nil
    }
    cachedList = find(win, 0)
    return cachedList
}

func axRows(_ table: AXUIElement, _ attr: String) -> [AXUIElement] {
    (axValue(table, attr) as? [AXUIElement]) ?? []
}

/// A row's labelled cells. Mail names them Mail.messageList.cell.view.addressLabel,
/// …subjectLabel, …dateLabel; a collapsed conversation also has a disclosureButton.
struct RowInfo { var sender = "", subject = "", date = "", conversation = false
    var key: String { [sender, subject, date].joined(separator: "\u{1F}") }
}

func rowInfo(_ row: AXUIElement) -> RowInfo {
    var info = RowInfo()
    let prefix = "Mail.messageList.cell.view."
    func walk(_ e: AXUIElement, _ depth: Int) {
        let id = axString(e, "AXIdentifier")
        if id.hasPrefix(prefix) {
            let text = axValue(e, kAXValueAttribute) as? String ?? ""
            switch id.dropFirst(prefix.count) {
            case "addressLabel": info.sender = text
            case "subjectLabel": info.subject = text
            case "dateLabel": info.date = text
            case "disclosureButton": info.conversation = true
            default: break
            }
        }
        guard depth < 6 else { return }
        for k in axChildren(e) { walk(k, depth + 1) }
    }
    walk(row, 0)
    return info
}

/// Call on selectionQueue.
func publishChecks() {
    let list = checks.map { c -> String in
        let subject = c.subject.isEmpty ? "(no subject)" : c.subject
        let flagged = !c.refs.isEmpty && c.refs.allSatisfy { (flagWas[$0] ?? -1) >= 0 }
        return flagged ? "⚑ " + subject : subject
    }
    DispatchQueue.main.async {
        checking = !list.isEmpty
        if list.isEmpty { checkHUD.hide() } else { checkHUD.show(list) }
    }
}

/// x: check the highlighted row(s), or uncheck if already checked.
func toggleCheck() {
    selectionQueue.async {
        guard let table = messageList() else { notify("Can't find Mail's message list."); return }
        let rows = axRows(table, "AXSelectedRows")
        guard !rows.isEmpty else { notify("No message selected"); return }
        let picked = rows.map { row -> Check in
            let info = rowInfo(row)
            return Check(key: info.key, subject: info.subject)
        }
        let keys = Set(picked.map(\.key))
        if checks.contains(where: { keys.contains($0.key) }) {
            let removed = checks.filter { keys.contains($0.key) }
            checks.removeAll { keys.contains($0.key) }
            publishChecks()
            restoreFlags(removed.flatMap(\.refs))
            return
        }
        var added = picked
        checks += added
        publishChecks()   // the panel first; flags follow
        let messages = readSelectedMessages()
        for m in messages {
            let base = baseSubject(m.subject)
            let i = added.firstIndex { baseSubject($0.subject) == base } ?? 0
            added[i].refs.append(m.ref)
            if flagWas[m.ref] == nil { flagWas[m.ref] = m.flag }
        }
        saveFlagWas()
        for c in added { if let i = checks.firstIndex(where: { $0.key == c.key }) { checks[i].refs = c.refs } }
        setFlags(messages.map { ($0.ref, grayFlag) })
    }
}

func clearChecks() {
    selectionQueue.async {
        let refs = checks.flatMap(\.refs)
        checks = []
        publishChecks()
        restoreFlags(refs)
    }
}

/// Clears the checks after an action, putting flags back first so nothing is
/// archived, moved or deleted with the temporary gray flag. Call on selectionQueue.
func finishChecks() {
    restoreFlags(checks.flatMap(\.refs))
    checks = []
    publishChecks()
}

/// Highlights exactly the checked rows in Mail and confirms it. Call on selectionQueue.
@discardableResult
func selectChecked() -> Bool {
    guard let table = messageList() else { notify("Can't find Mail's message list."); return false }
    let rows = axRows(table, "AXRows")
    var keyed = rows.map { (key: rowInfo($0).key, row: $0) }
    var want: [AXUIElement] = []
    for c in checks {
        guard let i = keyed.firstIndex(where: { $0.key == c.key }) else { continue }
        want.append(keyed.remove(at: i).row)
    }
    guard want.count == checks.count else {
        let missing = checks.count - want.count
        notify("\(missing) checked message\(missing == 1 ? " isn't" : "s aren't") in this list, so nothing was done.")
        return false
    }
    AXUIElementSetAttributeValue(table, "AXSelectedRows" as CFString, want as CFArray)
    for _ in 0..<5 {
        let got = axRows(table, "AXSelectedRows")
        if got.count == want.count && want.allSatisfy({ w in got.contains { CFEqual($0, w) } }) { return true }
        Thread.sleep(forTimeInterval: 0.05)
    }
    NSLog("GmailKeys: highlight didn't match the checked rows")
    notify("Couldn't highlight the checked messages, so nothing was done.")
    return false
}

/// Mail's menu-bar item at `path`, e.g. ["Message", "Flag", "Toggle Flag"].
func menuItem(_ path: [String]) -> AXUIElement? {
    guard let app = mailAXApp(), let bar = axElement(app, kAXMenuBarAttribute),
          let first = path.first else { return nil }
    var node = axChildren(bar).first { axString($0, kAXTitleAttribute) == first }
    for t in path.dropFirst() { node = node.flatMap { n in menuItems(n).first { axString($0, kAXTitleAttribute) == t } } }
    return node
}

/// Items of the menu under `e` (a menu bar item, or a menu item with a submenu).
func menuItems(_ e: AXUIElement) -> [AXUIElement] {
    axChildren(e).flatMap { k in axString(k, kAXRoleAttribute) == "AXMenu" ? axChildren(k) : [] }
}

/// Presses a menu item. AXPress returns after Mail has run the command, so
/// nothing has to wait and guess.
func press(_ item: AXUIElement?) -> Bool {
    guard let item, (axValue(item, kAXEnabledAttribute) as? Bool) != false else { return false }
    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
}

/// A key that acts on messages by pressing Mail's menu item `menu`, falling back
/// to `key` (its shortcut). Menu first because a posted shortcut can be taken by
/// another app's global hotkey: 1Password grabbed ⇧⌘L (Toggle Flag), 2026-11-27.
/// With checks, the checked rows are highlighted first; `keep` leaves them
/// checked and puts the highlight back afterwards.
func messageAction(menu: [String], keep: Bool = false, _ key: @escaping () -> Void) -> () -> Void {
    return {
        let withChecks = checking
        selectionQueue.async {
            guard withChecks else {
                if !press(menuItem(menu)) { DispatchQueue.main.async(execute: key) }
                return
            }
            let table = messageList()
            let before = table.map { axRows($0, "AXSelectedRows") } ?? []
            guard selectChecked() else { return }
            if !keep { finishChecks() }
            if !press(menuItem(menu)) {
                NSLog("GmailKeys: no menu item \(menu.joined(separator: " > ")), sending the shortcut")
                DispatchQueue.main.sync(execute: key)
                if keep { Thread.sleep(forTimeInterval: 0.2) }   // the shortcut is asynchronous
            }
            if keep, let table, !before.isEmpty {
                AXUIElementSetAttributeValue(table, "AXSelectedRows" as CFString, before as CFArray)
            }
        }
    }
}

/// s with checks: the gray flag is temporary, so s changes the flag each message
/// gets back when the checks clear. Gmail's rule: flag all unless all are flagged.
/// The panel marks flagged rows with ⚑.
func flagChecked() {
    selectionQueue.async {
        let refs = checks.flatMap(\.refs)
        guard !refs.isEmpty else { return }
        let allFlagged = refs.allSatisfy { (flagWas[$0] ?? -1) >= 0 }
        for r in refs { flagWas[r] = allFlagged ? -1 : max(flagWas[r] ?? -1, 0) }
        saveFlagWas()
        publishChecks()
    }
}

/// Fallback for s: never sends ⇧⌘L (see messageAction). Gmail's rule: flag all
/// unless all are flagged already.
func toggleFlagByScript() {
    runScript("""
        tell application "Mail"
          set ms to selected messages of message viewer 1
          set target to false
          repeat with i from 1 to count of ms
            if flagged status of (item i of ms) is false then set target to true
          end repeat
          repeat with i from 1 to count of ms
            set flagged status of (item i of ms) to target
          end repeat
        end tell
        """)
}

func setReadByScript(_ read: Bool) {
    runScript("""
        tell application "Mail"
          set ms to selected messages of message viewer 1
          repeat with i from 1 to count of ms
            set read status of (item i of ms) to \(read)
          end repeat
        end tell
        """)
}

/// I / U: Gmail's mark read / mark unread. Mail's menu item only toggles, and its
/// title ("Mark as Read" / "Mark as Unread") says which way. That's trusted only
/// for one plain message nobody re-highlighted; anything else goes by script.
func markRead(_ read: Bool) -> () -> Void {
    return {
        selectionQueue.async {
            let table = messageList()
            let before = table.map { axRows($0, "AXSelectedRows") } ?? []
            if checking {
                guard selectChecked() else { return }
                setReadByScript(read)
                if let table, !before.isEmpty {
                    AXUIElementSetAttributeValue(table, "AXSelectedRows" as CFString, before as CFArray)
                }
                return
            }
            if before.count == 1, !rowInfo(before[0]).conversation, let message = menuItem(["Message"]) {
                let titles = menuItems(message)
                let want = read ? "Mark as Read" : "Mark as Unread"
                let other = read ? "Mark as Unread" : "Mark as Read"
                if let item = titles.first(where: { axString($0, kAXTitleAttribute) == want }), press(item) { return }
                if titles.contains(where: { axString($0, kAXTitleAttribute) == other }) { return }   // already done
            }
            setReadByScript(read)
        }
    }
}

/// Presses Message › Move to › account › … › mailbox in Mail's menu bar.
func pressMoveMenu(_ mb: Mailbox) -> Bool {
    guard let app = mailAXApp(), let bar = axElement(app, kAXMenuBarAttribute) else { return false }
    func title(_ e: AXUIElement) -> String { axString(e, kAXTitleAttribute) }
    let items = menuItems
    func child(_ e: AXUIElement, _ t: String) -> AXUIElement? {
        items(e).first { title($0).caseInsensitiveCompare(t) == .orderedSame }
    }
    func search(_ e: AXUIElement, _ t: String, _ depth: Int) -> AXUIElement? {
        for i in items(e) {
            if title(i).caseInsensitiveCompare(t) == .orderedSame && items(i).isEmpty { return i }
            if depth < 6, let f = search(i, t, depth + 1) { return f }
        }
        return nil
    }
    guard let message = axChildren(bar).first(where: { title($0) == "Message" }),
          let moveTo = child(message, "Move to") else { return false }
    let root = child(moveTo, mb.accountLabel) ?? (mb.account.isEmpty ? moveTo : nil)
    guard let root else { return false }
    var node: AXUIElement? = root
    for part in mb.path.split(separator: "/").map(String.init) { node = node.flatMap { child($0, part) } }
    guard let target = node ?? search(root, mb.name, 0) else { return false }
    return AXUIElementPerformAction(target, kAXPressAction as CFString) == .success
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
        panel.collectionBehavior = [.moveToActiveSpace, .transient, .ignoresCycle]
        // Re-stack whenever any app comes to the front.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.place() }
        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.state = .active
        // A mask image (not a layer corner radius) also shapes the window's shadow,
        // so the corners stay clean.
        let r: CGFloat = 12
        let mask = NSImage(size: NSSize(width: r * 2 + 1, height: r * 2 + 1), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        mask.resizingMode = .stretch
        fx.maskImage = mask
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
        if follow == nil {   // keep up if the Mail window is moved or resized
            follow = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.place() }
        }
    }

    /// Mail's main (viewer) window: its frame in Cocoa coordinates, and its
    /// window-server number if it's on screen in the current Space.
    func mailWindow() -> (frame: NSRect, number: Int?, mailInFront: Bool)? {
        guard let mail = NSRunningApplication.runningApplications(withBundleIdentifier: mailBundleID).first
        else { return nil }
        let app = AXUIElementCreateApplication(mail.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let win = axElement(app, kAXMainWindowAttribute) ?? axElement(app, kAXFocusedWindowAttribute),
              let pv = axValue(win, kAXPositionAttribute), let sv = axValue(win, kAXSizeAttribute)
        else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sv as! AXValue, .cgSize, &size)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let frame = NSRect(x: pos.x, y: primaryHeight - pos.y - size.height, width: size.width, height: size.height)
        // AX and the window server both use top-left coordinates, so match on bounds.
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let number = infos.first { info in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == mail.processIdentifier,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { return false }
            return abs(r.minX - pos.x) < 2 && abs(r.minY - pos.y) < 2 && abs(r.width - size.width) < 2
        }?[kCGWindowNumber as String] as? Int
        return (frame, number, mail.isActive)
    }

    /// Sits on Mail's window: above it, and under any app in front of it.
    /// Mail in front: floating, so Mail's own windows don't cover it. Otherwise:
    /// a normal window stacked right above Mail's, so other apps cover it too.
    /// Mail's window not on screen (another Space, minimized, hidden): hidden.
    func place() {
        guard !subjects.isEmpty else { return }
        guard let mail = mailWindow(), let number = mail.number else { panel.orderOut(nil); return }
        let area = mail.frame
        let natural = stack.fittingSize
        let width = min(max(natural.width, 280), min(620, area.width - 40))
        let frame = NSRect(x: (area.midX - width / 2).rounded(), y: (area.minY + 24).rounded(),
                           width: width, height: natural.height)
        if frame != panel.frame { panel.setFrame(frame, display: true); panel.invalidateShadow() }
        if mail.mailInFront {
            panel.level = .floating
            panel.orderFrontRegardless()
        } else {
            panel.level = .normal
            panel.order(.above, relativeTo: number)
        }
    }

    func hide() {
        subjects = []
        follow?.invalidate()
        follow = nil
        panel.orderOut(nil)
    }
}

let checkHUD = CheckHUD()

func openMovePicker(checkedOnly: Bool = false) {
    if picker == nil { picker = MovePicker() }
    picker?.movesChecked = checkedOnly
    picker?.open()
}

// MARK: - Key maps (matched on the typed character)

let keymap: [String: () -> Void] = [
    "j": { send(Key.down) },
    "k": { send(Key.up) },
    "x": { toggleCheck() },                                  // Check / uncheck
    "e": messageAction(menu: ["Message", "Archive"]) { send(Key.a, [.maskControl, .maskCommand]) },
    "#": messageAction(menu: ["Edit", "Delete"]) { send(Key.delete) },
    "!": messageAction(menu: ["Message", "Move to Junk"]) { send(Key.j, [.maskShift, .maskCommand]) },
    "r": { send(Key.r, .maskCommand) },                      // Reply
    "a": { send(Key.r, [.maskShift, .maskCommand]) },        // Reply All
    "f": { send(Key.f, [.maskShift, .maskCommand]) },        // Forward
    "c": { send(Key.n, .maskCommand) },                      // New Message
    "s": { checking ? flagChecked() : messageAction(menu: ["Message", "Flag", "Toggle Flag"]) { toggleFlagByScript() }() },
    "I": markRead(true),
    "U": markRead(false),
    "/": { send(Key.f, [.maskAlternate, .maskCommand]) },    // Mailbox search
    "z": { send(Key.z, .maskCommand) },                      // Undo
    "v": { openMovePicker(checkedOnly: checking) },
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

    if isEsc { clearChecks(); return true }

    if pendingG {
        clearPending()
        if let action = gmap[ch] {
            if checking { clearChecks() }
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
    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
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
    // Warm up: the first Apple Event to Mail costs ~100 ms, and the mailbox list
    // makes the first v instant. Skipped if Mail isn't open (it would launch it).
    if !NSRunningApplication.runningApplications(withBundleIdentifier: mailBundleID).isEmpty {
        refreshMailboxes()
        restoreLeftoverFlags()
    }
} else {
    NSLog("GmailKeys: no Accessibility permission, showing setup")
    setup = SetupController()
    setup?.show()
}
app.run()
