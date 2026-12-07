#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public let whatsAppBundleID = "net.whatsapp.WhatsApp"

/// Drives WhatsApp for Mac (a Catalyst app) through Accessibility, in the background: its own
/// send link (`whatsapp://send?phone=`) opens a one-to-one chat without bringing WhatsApp forward;
/// a group, which has no link, opens by pressing its row in the chat list (paged with
/// AXScrollDownByPage until the row shows). The composer takes the text as its AXValue, and Return
/// posted to WhatsApp sends it. Before typing, the chat header must name the chat banterd meant
/// (your own chat's ends in "(You)"; a group's is its name, with Chat › Group Info in the menu
/// bar), and the composer must be empty, so a draft is never touched. Afterwards WhatsApp goes back
/// to the chat it was showing (Chat › Close Chat when it showed none) and its list to where it was.
/// Error messages name the step, never the text.
public final class AXWhatsApp: WhatsAppDriver {
    public init() {}
    public var isBuilt: Bool { true }

    var pid: pid_t? { NSRunningApplication.runningApplications(withBundleIdentifier: whatsAppBundleID).first?.processIdentifier }

    func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }

    func children(_ el: AXUIElement) -> [AXUIElement] { attr(el, kAXChildrenAttribute) ?? [] }
    func role(_ el: AXUIElement) -> String { attr(el, kAXRoleAttribute) ?? "" }

    static func clean(_ s: String?) -> String { AXName.clean(s) }

    func identifier(_ el: AXUIElement) -> String { Self.clean(attr(el, "AXIdentifier")) }

    /// What WhatsApp's controls are called: their description, else their title.
    func label(_ el: AXUIElement) -> String {
        let d = Self.clean(attr(el, kAXDescriptionAttribute))
        return d.isEmpty ? Self.clean(attr(el, kAXTitleAttribute)) : d
    }

    func value(_ el: AXUIElement) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) == .success, let v else { return "" }
        if let s = v as? String { return s }
        if let a = v as? NSAttributedString { return a.string }
        return ""
    }

    func frame(_ el: AXUIElement) -> CGRect? {
        guard let pv: AXValue = attr(el, kAXPositionAttribute), let sv: AXValue = attr(el, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv, .cgPoint, &p)
        AXValueGetValue(sv, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    func window() throws -> AXUIElement {
        guard let pid else { throw BanterError("unavailable", "WhatsApp isn't running", reason: "whatsapp_down") }
        let app = AXUIElementCreateApplication(pid)
        // WhatsApp opens small hidden windows of its own (a link being opened, say), and one of
        // them can be the main window: the chats window is the one that holds the chat list.
        var all: [AXUIElement] = attr(app, kAXWindowsAttribute) ?? []
        if let m: AXUIElement = attr(app, kAXMainWindowAttribute) { all.insert(m, at: 0) }
        if let w = all.first(where: { chatList($0) != nil }) { return w }
        // Roles and counts only, never labels: enough to see what WhatsApp shows instead.
        func shape(_ el: AXUIElement, _ depth: Int) -> String {
            let kids = children(el)
            let inner = depth > 0 && !kids.isEmpty ? "[" + kids.prefix(8).map { shape($0, depth - 1) }.joined(separator: ",") + (kids.count > 8 ? ",+\(kids.count - 8)" : "") + "]" : (kids.isEmpty ? "" : "{\(kids.count)}")
            return "\(role(el).replacingOccurrences(of: "AX", with: ""))/\(label(el).count)\(inner)"
        }
        let seen = all.map { shape($0, 3) }
        throw BanterError("internal", "WhatsApp UI: no chats window (windows: \(seen.joined(separator: "; ")))")
    }

    func find(_ root: AXUIElement, limit: Int = 3000, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue = [root]
        var seen = 0
        while !queue.isEmpty, seen < limit {
            let el = queue.removeFirst()
            seen += 1
            if match(el) { return el }
            queue.append(contentsOf: children(el))
        }
        return nil
    }

    /// Windows holding one chat of their own (WhatsApp names their content Chat_Window). While
    /// its main window shows no chat, WhatsApp sometimes opens a send link in one of these.
    func chatWindows() -> [AXUIElement] {
        guard let pid else { return [] }
        let all: [AXUIElement] = attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) ?? []
        return all.filter { w in chatList(w) == nil && find(w, limit: 60, { identifier($0) == "Chat_Window" }) != nil }
    }

    /// Closes a chat window banterd's link opened: its close button, pressed again if it's
    /// still there (WhatsApp ignores it while the window is still settling).
    func closeChatWindow(_ w: AXUIElement) {
        for attempt in 0..<3 {
            let button: AXUIElement? = attr(w, kAXCloseButtonAttribute)
                ?? children(w).first { (attr($0, kAXSubroleAttribute) as String?) == (kAXCloseButtonSubrole as String) }
            guard let button else { break }
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.5) }
            _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
            if (try? poll(1.5, "the chat window didn't close") { chatWindows().contains(where: { CFEqual($0, w) }) ? nil : true }) != nil { return }
        }
        log("whatsapp: couldn't close the chat window a link opened")
    }

    func chatList(_ w: AXUIElement) -> AXUIElement? {
        find(w, limit: 400) { role($0) == kAXGroupRole && label($0) == "List of chats" }
    }

    /// The open chat's header: the button atop the conversation pane, right of the chat list
    /// (WhatsApp names it NavigationBar_HeaderViewButton). nil when no chat is open.
    func header(_ w: AXUIElement) -> String? {
        if let b = find(w, limit: 800, { role($0) == kAXButtonRole && identifier($0) == "NavigationBar_HeaderViewButton" }) {
            let l = label(b)
            return l.isEmpty ? nil : l
        }
        // A WhatsApp without identifiers: the first named button there, while a chat is open.
        guard composer(w) != nil, let wf = frame(w) else { return nil }
        let listRight = chatList(w).flatMap(frame).map { $0.maxX } ?? wf.minX
        var found: String?
        _ = find(w, limit: 600) { el in
            guard role(el) == kAXButtonRole, let f = frame(el), f.minX >= listRight - 1, f.minY < wf.minY + 70 else { return false }
            let l = label(el)
            if !l.isEmpty, !["More", "Search", "Video call", "Voice call"].contains(l) { found = l; return true }
            return false
        }
        return found
    }

    func composer(_ w: AXUIElement) -> AXUIElement? {
        find(w) { role($0) == kAXTextAreaRole && label($0) == "Compose message" }
    }

    func poll<T>(_ timeout: TimeInterval, _ what: String, _ body: () -> T?) throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let v = body() { return v }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        throw BanterError("internal", "WhatsApp UI: \(what)")
    }

    func open(phone: String) throws {
        let digits = ContactBook.digits(phone)
        guard !digits.isEmpty, let url = URL(string: "whatsapp://send?phone=\(digits)") else { throw BanterError.bad("no phone number") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        let sem = DispatchSemaphore(value: 0)
        var failure: Error?
        NSWorkspace.shared.open(url, configuration: config) { _, err in failure = err; sem.signal() }
        guard sem.wait(timeout: .now() + 5) == .success else { throw BanterError("internal", "WhatsApp UI: open the chat: no answer") }
        if let failure { throw BanterError("internal", "WhatsApp UI: open the chat: \(failure)") }
    }

    func postKey(_ code: CGKeyCode) {
        guard let pid else { return }
        CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)?.postToPid(pid)
        CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)?.postToPid(pid)
    }

    func isTarget(_ header: String?, _ t: WhatsAppTarget) -> Bool {
        guard let h = header else { return false }
        if let g = t.group { return h == Self.clean(g) && menuItem("group_info") != nil }
        if t.isSelf { return h.hasSuffix("(You)") }
        return t.names.map(Self.clean).contains(h)
    }

    /// An item of WhatsApp's menu bar by its identifier (without the direction mark WhatsApp puts
    /// before it): Chat › Close Chat is `close_chat`, Group Info `group_info` (only while a group
    /// is open). WhatsApp keeps them enabled while it's in the background.
    func menuItem(_ id: String) -> AXUIElement? {
        guard let pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let bar: AXUIElement = attr(app, kAXMenuBarAttribute) else { return nil }
        return find(bar, limit: 1500) { role($0) == kAXMenuItemRole && identifier($0) == id }
    }

    /// The chat list's rows named `name` (a row's label is the chat's name).
    func rows(named name: String, in list: AXUIElement) -> [AXUIElement] {
        var out: [AXUIElement] = []
        _ = find(list, limit: 400) { el in
            if role(el) == kAXButtonRole {
                let l = label(el)
                if l == name || l.hasPrefix(name + ",") { out.append(el) }
            }
            return false
        }
        return out
    }

    func rowSignature(_ list: AXUIElement) -> [String] {
        children(list).filter { role($0) == kAXButtonRole }.map { label($0) }
    }

    /// Presses the group's row, paging the list down until it shows. Answers how many pages it
    /// moved, so the list can go back.
    func openGroup(_ name: String, _ w: AXUIElement) throws -> Int {
        guard let list = chatList(w) else { throw BanterError("internal", "WhatsApp UI: the chat list not found") }
        let want = Self.clean(name)
        var pages = 0
        while true {
            let found = rows(named: want, in: list)
            if found.count > 1 { pageBack(list, pages); throw BanterError("internal", "WhatsApp UI: two chats in the list have this group's name") }
            if let row = found.first {
                // A row cut off at the list's edge or under its search bar doesn't open when
                // pressed: scroll it in first (one more page back afterwards covers that scroll).
                let at = frame(row)
                _ = AXUIElementPerformAction(row, "AXScrollToVisible" as CFString)
                Thread.sleep(forTimeInterval: 0.2)
                if frame(row) != at { pages += 1; Thread.sleep(forTimeInterval: 0.2) }
                let r = AXUIElementPerformAction(row, kAXPressAction as CFString)
                guard r == .success else { pageBack(list, pages); throw BanterError("internal", "WhatsApp UI: couldn't press the group's row (\(r.rawValue))") }
                return pages
            }
            guard pages < 40 else { break }
            let before = rowSignature(list)
            guard AXUIElementPerformAction(list, "AXScrollDownByPage" as CFString) == .success else { break }
            pages += 1
            var moved = false
            for _ in 0..<10 {
                Thread.sleep(forTimeInterval: 0.1)
                if rowSignature(list) != before { moved = true; break }
            }
            if !moved { break } // the end of the list
        }
        pageBack(list, pages)
        throw BanterError("internal", "WhatsApp UI: the group isn't in the chat list")
    }

    func pageBack(_ list: AXUIElement, _ pages: Int) {
        guard pages > 0 else { return }
        for _ in 0..<pages {
            _ = AXUIElementPerformAction(list, "AXScrollUpByPage" as CFString)
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    /// Puts WhatsApp back as it was: the list paged back to where it was, then the chat it showed
    /// pressed in the list, or Chat › Close Chat when it showed none.
    func restore(_ before: String?, _ w: AXUIElement, pages: Int = 0) {
        if pages > 0, let list = chatList(w) { pageBack(list, pages) }
        guard let before else {
            if header(w) != nil, let close = menuItem("close_chat") {
                _ = AXUIElementPerformAction(close, kAXPressAction as CFString)
            }
            return
        }
        guard header(w) != before, let list = chatList(w) else { return }
        let row = find(list, limit: 400) { el in
            guard role(el) == kAXButtonRole else { return false }
            let l = label(el)
            return l == before || l.hasPrefix(before + ",")
        }
        if let row {
            _ = AXUIElementPerformAction(row, "AXScrollToVisible" as CFString)
            Thread.sleep(forTimeInterval: 0.2)
            _ = AXUIElementPerformAction(row, kAXPressAction as CFString)
        } else { log("whatsapp: couldn't go back to the chat it showed") }
    }

    /// Failures before anything is typed or pressed (the chat, the bubble or the reply bar
    /// wasn't found) say so with reason `not_sent`, so a retry with the same client_id runs again.
    func beforeSending<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch var e as BanterError where e.kind == "internal" {
            if e.reason == nil { e.reason = "not_sent" }
            throw e
        }
    }

    /// Opens the target's chat, checks its header, runs body, then puts WhatsApp back as it was.
    func withChat<T>(_ target: WhatsAppTarget, _ body: (AXUIElement) throws -> T) throws -> T {
        var w = try beforeSending { try window() }
        let before = header(w)
        let windowsBefore = chatWindows()
        var opened: AXUIElement? // a chat window the link opened, closed afterwards
        var pages = 0
        if let group = target.group {
            if !isTarget(before, target) { pages = try beforeSending { try openGroup(group, w) } }
        } else if let phone = target.phone {
            try beforeSending { try open(phone: phone) }
        } else {
            throw BanterError.bad("no phone or group")
        }
        defer {
            cancelOverlays()
            if let opened {
                closeChatWindow(opened)
            } else {
                if let win = try? window() { w = win }
                restore(before, w, pages: pages)
            }
        }
        _ = try beforeSending {
            try poll(6, "the chat didn't open") { () -> String? in
                if let win = try? window() {
                    w = win
                    let h = header(win)
                    if isTarget(h, target) { return h }
                }
                // A one-to-one chat the link opened in a window of its own.
                guard target.group == nil else { return nil }
                for cw in chatWindows() {
                    let h = header(cw)
                    guard isTarget(h, target) else { continue }
                    w = cw
                    if !windowsBefore.contains(where: { CFEqual($0, cw) }) { opened = cw }
                    return h
                }
                return nil
            }
        }
        return try body(w)
    }

    func composerOrRefuse(_ w: AXUIElement) throws -> AXUIElement {
        guard let field = try? poll(3, "the message field not found", { composer(w) }) else {
            throw BanterError("refused", "WhatsApp shows no message field in this chat (only admins can send, or you're no longer in it)", reason: "read_only")
        }
        guard Self.clean(value(field)).isEmpty else {
            throw BanterError("refused", "WhatsApp has a draft in this chat; banterd won't touch it", reason: "draft_open")
        }
        return field
    }

    /// Types into the (empty) composer and posts Return; clears the field if it didn't send.
    func typeAndSend(_ field: AXUIElement, _ text: String) throws {
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let r = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString)
        guard r == .success else { throw BanterError("internal", "WhatsApp UI: couldn't set the message field (\(r.rawValue))", reason: "not_sent") }
        guard Self.clean(value(field)) == Self.clean(text) else {
            _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
            throw BanterError("internal", "WhatsApp UI: the message field didn't take the text", reason: "not_sent")
        }
        // WhatsApp fetches a link's preview while the link sits in the composer and sends a bare
        // link when Return comes first: give it a moment.
        if WhatsAppStore.firstURL(text) != nil { Thread.sleep(forTimeInterval: 2.5) }
        postKey(36) // Return
        do {
            _ = try poll(4, "Return didn't send") { Self.clean(value(field)).isEmpty ? true : nil }
        } catch {
            _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
            throw error
        }
    }

    public func sendText(_ target: WhatsAppTarget, text: String, dryRun: Bool) throws {
        try withChat(target) { w in
            let field = try composerOrRefuse(w)
            if dryRun { return }
            try typeAndSend(field, text)
        }
    }

    // MARK: files

    /// The clipboard as it was, every item and type, so it can be put back.
    func savePasteboard(_ pb: NSPasteboard) -> [[(NSPasteboard.PasteboardType, Data)]] {
        (pb.pasteboardItems ?? []).map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } }
    }

    func restorePasteboard(_ pb: NSPasteboard, _ saved: [[(NSPasteboard.PasteboardType, Data)]]) {
        pb.clearContents()
        let items = saved.map { pairs -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (t, d) in pairs { item.setData(d, forType: t) }
            return item
        }
        if !items.isEmpty { pb.writeObjects(items) }
    }

    /// The send editor's recipient must be the chat banterd opened: your own chat's chip says
    /// "You"; another's names the chat as its header does (or its first word).
    func chipNamesChat(_ chip: String, header: String?, _ t: WhatsAppTarget) -> Bool {
        let c = Self.clean(chip)
        guard !c.isEmpty else { return false }
        if t.isSelf { return c == "You" || header?.hasPrefix(c) == true }
        guard let h = header.map(Self.clean) else { return false }
        return c == h || h.hasPrefix(c + " ")
    }

    func discardEditor() {
        if let back = findInApp(limit: 3000, { identifier($0) == "MultiSend_BackButton" }) {
            _ = AXUIElementPerformAction(back, kAXPressAction as CFString)
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// Pastes the file into the chat's empty composer (Edit › Paste, with the file on the
    /// clipboard for a moment and the clipboard put back right after), which opens WhatsApp's
    /// send editor for that chat, checks the editor names that chat, and presses its Send.
    public func sendFile(_ target: WhatsAppTarget, path: String, dryRun: Bool) throws {
        try withChat(target) { w in
            let field = try composerOrRefuse(w)
            let header = self.header(w)
            let send = try beforeSending { () -> AXUIElement in
                _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                Thread.sleep(forTimeInterval: 0.3)
                guard let paste = menuItem("paste") ?? menuItem("paste:") else {
                    throw BanterError("internal", "WhatsApp UI: Edit › Paste not found")
                }
                let pb = NSPasteboard.general
                let saved = savePasteboard(pb)
                pb.clearContents()
                pb.writeObjects([URL(fileURLWithPath: path) as NSURL])
                let pressed = AXUIElementPerformAction(paste, kAXPressAction as CFString)
                // WhatsApp reads the file from the clipboard after its editor opens: put the
                // clipboard back only once it has had time to (sooner, and Send sends nothing).
                let editor = try? poll(5, "the send editor didn't open") {
                    findInApp(limit: 3000) { identifier($0) == "WAMultiSendBottomBarView_SendButton" }
                }
                if editor != nil { Thread.sleep(forTimeInterval: 1.5) }
                restorePasteboard(pb, saved)
                guard pressed == .success, let editor else {
                    discardEditor()
                    throw BanterError("internal", "WhatsApp UI: the send editor didn't open (\(pressed.rawValue))")
                }
                let chips = allInApp(limit: 3000) { identifier($0).hasPrefix("WAMultiSendBottomBarView_AudienceSelector") && role($0) == kAXButtonRole }
                guard chips.count == 1, chipNamesChat(label(chips[0]), header: header, target) else {
                    discardEditor()
                    throw BanterError("internal", "WhatsApp UI: the send editor names \(chips.count) recipients, not this chat")
                }
                return editor
            }
            if dryRun { discardEditor(); return }
            let r = AXUIElementPerformAction(send, kAXPressAction as CFString)
            guard r == .success else {
                discardEditor()
                throw BanterError("internal", "WhatsApp UI: couldn't press Send (\(r.rawValue))", reason: "not_sent")
            }
            // Still open: it didn't take the press. Discarding it sends nothing.
            if (try? poll(5, "the send editor didn't close") {
                findInApp(limit: 3000) { identifier($0) == "WAMultiSendBottomBarView_SendButton" } == nil ? true : nil
            }) == nil {
                discardEditor()
                throw BanterError("internal", "WhatsApp UI: the send editor didn't take Send", reason: "not_sent")
            }
        }
    }

    // MARK: bubbles and their menu

    var app: AXUIElement? { pid.map(AXUIElementCreateApplication) }

    /// Anywhere in WhatsApp's windows, popovers included (a popover hides the chats window's content).
    func findInApp(limit: Int = 4000, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
        guard let app else { return nil }
        let wins: [AXUIElement] = attr(app, kAXWindowsAttribute) ?? []
        for w in wins { if let e = find(w, limit: limit, match) { return e } }
        return nil
    }

    func allInApp(limit: Int = 4000, _ match: (AXUIElement) -> Bool) -> [AXUIElement] {
        guard let app else { return [] }
        var out: [AXUIElement] = []
        for w in (attr(app, kAXWindowsAttribute) ?? []) as [AXUIElement] { _ = find(w, limit: limit) { if match($0) { out.append($0) }; return false } }
        return out
    }

    func bool(_ el: AXUIElement, _ name: String) -> Bool { (attr(el, name) as Bool?) ?? false }

    /// A label or text with its whitespace collapsed and its comma-separated parts trimmed
    /// (WhatsApp separates a bubble label's parts with ", ").
    static func flat(_ s: String) -> String {
        clean(s).split(separator: ",", omittingEmptySubsequences: false).map {
            $0.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        }.joined(separator: ",")
    }

    /// Whether a bubble's label is the hinted message's: WhatsApp labels a bubble "Your message,
    /// <text>,<time>,Sent to <chat>,<status>" or "Message from <name>,<text>,…" ("Replying to …"
    /// for a reply); your own carry "Sent to".
    func bubbleMatches(_ el: AXUIElement, _ h: WhatsAppHint) -> Bool {
        let l = Self.flat(label(el))
        guard l.contains(",Sent to ") == h.fromMe else { return false }
        guard let text = h.text.map(Self.flat), !text.isEmpty else { return false }
        return l.contains("," + text + ",") || l.hasSuffix("," + text) || l.hasPrefix(text + ",")
    }

    func transcript(_ w: AXUIElement) -> AXUIElement? {
        find(w, limit: 1500) { identifier($0) == "ChatMessagesTableView" }
    }

    func bubbles(_ table: AXUIElement) -> [AXUIElement] {
        children(table).filter { identifier($0) == "WAMessageBubbleTableViewCell" }
            .sorted { (frame($0)?.minY ?? 0) < (frame($1)?.minY ?? 0) }
    }

    /// The hinted message's bubble, paging the chat up (at most 8 pages) until it shows.
    func bubble(_ h: WhatsAppHint, _ w: AXUIElement) throws -> AXUIElement {
        guard h.text != nil else {
            throw BanterError("unavailable", "banterd finds WhatsApp messages by their text; this one has none", reason: "not_built")
        }
        guard let table = try? poll(3, "the chat's messages not found", { transcript(w) }) else {
            throw BanterError("internal", "WhatsApp UI: the chat's messages not found")
        }
        // A chat just opened fills its bubbles in a moment later.
        _ = try? poll(2.5, "no bubbles") { bubbles(table).contains { bubbleMatches($0, h) } ? true : nil }
        for page in 0...8 {
            let hits = bubbles(table).filter { bubbleMatches($0, h) }
            if hits.count > h.fromEnd {
                let el = hits[hits.count - 1 - h.fromEnd]
                _ = AXUIElementPerformAction(el, "AXScrollToVisible" as CFString)
                return el
            }
            guard page < 8, AXUIElementPerformAction(table, "AXScrollUpByPage" as CFString) == .success else { break }
            Thread.sleep(forTimeInterval: 0.35)
        }
        // Counts only: how many bubbles, how many of yours, how many with the text.
        let all = bubbles(table)
        let mine = all.filter { Self.flat(label($0)).contains(",Sent to ") }.count
        let texts = all.filter { b in h.text.map { Self.flat(label(b)).contains(Self.flat($0)) } ?? false }.count
        throw BanterError("internal", "WhatsApp UI: the message's bubble not found (bubbles \(all.count), yours \(mine), with its text \(texts), table children \(children(table).count))")
    }

    /// Opens the bubble's menu and presses the item WhatsApp identifies as `id` (reply, react,
    /// edit, delete, …).
    func pressMenuItem(_ bubble: AXUIElement, _ id: String) throws {
        let r = AXUIElementPerformAction(bubble, kAXShowMenuAction as CFString)
        guard r == .success else { throw BanterError("internal", "WhatsApp UI: the message's menu didn't open (\(r.rawValue))") }
        let item = try poll(2, "the message's menu has no \(id)") { findInApp(limit: 3000) { role($0) == kAXMenuItemRole && identifier($0) == id } }
        guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
            throw BanterError("internal", "WhatsApp UI: couldn't press \(id)")
        }
    }

    /// Closes a reaction tray, emoji picker or menu left open.
    func cancelOverlays() {
        for _ in 0..<3 {
            let open = findInApp(limit: 3000) { el in
                let r = role(el)
                return r == "AXPopover" || r == kAXMenuRole && frame(el).map { $0.width > 0 && $0.height > 0 } == true
                    || identifier(el).hasPrefix("ReactionsTray_")
            }
            guard let open else { return }
            var target = open
            if identifier(open).hasPrefix("ReactionsTray_"), let parent: AXUIElement = attr(open, kAXParentAttribute) { target = parent }
            _ = AXUIElementPerformAction(target, kAXCancelAction as CFString)
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    // MARK: reactions

    public func react(_ target: WhatsAppTarget, hint: WhatsAppHint, emoji: String, remove: Bool) throws {
        try withChat(target) { w in
            try beforeSending { try pressMenuItem(try bubble(hint, w), "react") }
            // The tray: WhatsApp's quick six first, then your own reaction in the seventh place
            // when it's another emoji (otherwise a + there opens the picker).
            // It slides in: wait until it has its six and has settled before reading or pressing it.
            _ = try beforeSending {
                try poll(2, "the reaction tray didn't open") { () -> Bool? in
                    let t = allInApp(limit: 3000) { identifier($0) == "ReactionsTray_ReactionButton" }
                    return t.count >= WhatsAppReactions.quick.count && t.allSatisfy({ !label($0).isEmpty }) ? true : nil
                }
            }
            Thread.sleep(forTimeInterval: 0.6)
            let tray = allInApp(limit: 3000) { identifier($0) == "ReactionsTray_ReactionButton" }
                .sorted { (frame($0)?.minX ?? 0) < (frame($1)?.minX ?? 0) }
            let selected = tray.firstIndex { bool($0, kAXSelectedAttribute) }
            if remove {
                guard let i = selected else { cancelOverlays(); return } // nothing of yours there
                guard i < WhatsAppReactions.quick.count else {
                    cancelOverlays()
                    throw BanterError("refused", "WhatsApp for Mac takes back only its quick reactions (👍 ❤️ 😂 😮 😢 🙏); react with another to replace it",
                                      reason: "custom_reaction")
                }
                _ = AXUIElementPerformAction(tray[i], kAXPressAction as CFString)
                Thread.sleep(forTimeInterval: 0.6)
                return
            }
            if let i = tray.prefix(WhatsAppReactions.quick.count).firstIndex(where: { WhatsAppReactions.same(label($0), emoji) }) {
                if i != selected { _ = AXUIElementPerformAction(tray[i], kAXPressAction as CFString); Thread.sleep(forTimeInterval: 0.6) } else { cancelOverlays() }
                return
            }
            if let i = selected, i >= WhatsAppReactions.quick.count, WhatsAppReactions.same(label(tray[i]), emoji) { cancelOverlays(); return }
            // Any other emoji: WhatsApp's picker, searched by the emoji itself.
            let plus = findInApp(limit: 3000) { identifier($0) == "ReactionsTray_PlusSign" } ?? (tray.count > WhatsAppReactions.quick.count ? tray[WhatsAppReactions.quick.count] : nil)
            guard let plus, AXUIElementPerformAction(plus, kAXPressAction as CFString) == .success else {
                cancelOverlays(); throw BanterError("internal", "WhatsApp UI: the reaction picker didn't open", reason: "not_sent")
            }
            let pick = try beforeSending { () -> AXUIElement in
                let search = try poll(2, "the reaction picker didn't open") {
                    findInApp(limit: 3000) { role($0) == kAXTextFieldRole && (attr($0, kAXSubroleAttribute) as String?) == "AXSearchField" }
                }
                Thread.sleep(forTimeInterval: 0.4)
                _ = AXUIElementSetAttributeValue(search, kAXValueAttribute as CFString, emoji as CFString)
                return try poll(2, "the picker doesn't have this emoji") {
                    findInApp(limit: 3000) { identifier($0) == "ReactionsKeyboard_Reaction" && WhatsAppReactions.same(label($0), emoji) }
                }
            }
            _ = AXUIElementPerformAction(pick, kAXPressAction as CFString)
            // An emoji with skin tones asks which: the one that is exactly this emoji.
            Thread.sleep(forTimeInterval: 0.4)
            let tones = allInApp(limit: 3000) { identifier($0) == "EmojiSkinTone_Emoji" }
            if !tones.isEmpty {
                guard let tone = tones.first(where: { label($0) == emoji }) ?? tones.first(where: { WhatsAppReactions.same(label($0), emoji) }) ?? tones.first else { return }
                _ = AXUIElementPerformAction(tone, kAXPressAction as CFString)
            }
            Thread.sleep(forTimeInterval: 0.6)
        }
    }

    // MARK: replies

    public func reply(_ target: WhatsAppTarget, hint: WhatsAppHint, text: String) throws {
        try withChat(target) { w in
            _ = try composerOrRefuse(w)
            let dismiss = try beforeSending { () -> AXUIElement in
                try pressMenuItem(try bubble(hint, w), "reply")
                return try poll(2, "the reply bar didn't open") { find(w, limit: 3000) { identifier($0) == "ReplyContextView_DismissButton" } }
            }
            do {
                let field = try composerOrRefuse(w)
                try typeAndSend(field, text)
            } catch {
                _ = AXUIElementPerformAction(dismiss, kAXPressAction as CFString)
                throw error
            }
        }
    }

    // MARK: read

    public func markRead(_ target: WhatsAppTarget) throws {
        try withChat(target) { _ in
            // Opening it marks its messages read; a chat marked unread by hand keeps the mark
            // until Chat › Mark as Read.
            Thread.sleep(forTimeInterval: 0.8)
            if let item = menuItem("mark_as_read") { _ = AXUIElementPerformAction(item, kAXPressAction as CFString) }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
}
#endif
