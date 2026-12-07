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
        if let row { _ = AXUIElementPerformAction(row, kAXPressAction as CFString) }
        else { log("whatsapp: couldn't go back to the chat it showed") }
    }

    public func sendText(_ target: WhatsAppTarget, text: String, dryRun: Bool) throws {
        var w = try window()
        let before = header(w)
        var pages = 0
        if let group = target.group {
            if !isTarget(before, target) { pages = try openGroup(group, w) }
        } else if let phone = target.phone {
            try open(phone: phone)
        } else {
            throw BanterError.bad("no phone or group")
        }
        defer { restore(before, w, pages: pages) }
        _ = try poll(6, "the chat didn't open") { () -> String? in
            guard let win = try? window() else { return nil }
            w = win
            let h = header(win)
            return isTarget(h, target) ? h : nil
        }
        guard let field = try? poll(3, "the message field not found", { composer(w) }) else {
            throw BanterError("refused", "WhatsApp shows no message field in this chat (only admins can send, or you're no longer in it)", reason: "read_only")
        }
        guard Self.clean(value(field)).isEmpty else {
            throw BanterError("refused", "WhatsApp has a draft in this chat; banterd won't touch it", reason: "draft_open")
        }
        if dryRun { return }
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let r = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString)
        guard r == .success else { throw BanterError("internal", "WhatsApp UI: couldn't set the message field (\(r.rawValue))") }
        guard Self.clean(value(field)) == Self.clean(text) else {
            _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
            throw BanterError("internal", "WhatsApp UI: the message field didn't take the text")
        }
        postKey(36) // Return
        do {
            _ = try poll(4, "Return didn't send") { Self.clean(value(field)).isEmpty ? true : nil }
        } catch {
            _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
            throw error
        }
    }
}
#endif
