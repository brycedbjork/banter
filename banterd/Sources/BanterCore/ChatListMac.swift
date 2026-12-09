#if os(macOS)
import AppKit
import ApplicationServices
import Foundation

/// Reads typing from the chat lists on screen: Messages' conversation list (its rows' labels are
/// "<name>, <last message or typing phrase>, <time>") and WhatsApp's "List of chats" (each row a
/// button named for its chat, with its subtitle and time as its value). Reads only: no
/// window is raised, nothing scrolled, pressed or activated. The lists are found once and kept
/// while they stay valid, so a poll costs one label read per visible row.
public final class AXChatLists: ChatListReader {
    let messagesPhrases: TypingPhrases
    let whatsAppPhrases: TypingPhrases
    let lock = NSLock()
    var cache: [String: (pid: pid_t, list: AXUIElement)] = [:]
    /// When finding a list last failed, so a missing window isn't searched for on every poll.
    var missedAt: [String: Date] = [:]

    public init(messages: TypingPhrases = .messages(), whatsApp: TypingPhrases = .whatsApp) {
        messagesPhrases = messages
        whatsAppPhrases = whatsApp
    }

    func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }

    func children(_ el: AXUIElement) -> [AXUIElement] { attr(el, kAXChildrenAttribute) ?? [] }
    func role(_ el: AXUIElement) -> String { attr(el, kAXRoleAttribute) ?? "" }
    func text(_ el: AXUIElement, _ name: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return "" }
        if let s = v as? String { return s }
        if let a = v as? NSAttributedString { return a.string }
        return ""
    }

    func label(_ el: AXUIElement) -> String {
        let d = AXName.clean(text(el, kAXDescriptionAttribute))
        return d.isEmpty ? AXName.clean(text(el, kAXTitleAttribute)) : d
    }

    func find(_ root: AXUIElement, limit: Int, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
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

    func isMessagesList(_ el: AXUIElement) -> Bool { text(el, "AXIdentifier") == "ConversationList" }
    func isWhatsAppList(_ el: AXUIElement) -> Bool { role(el) == kAXGroupRole && label(el) == "List of chats" }

    func list(_ app: String, bundle: String, limit: Int, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.processIdentifier else {
            cache[app] = nil
            return nil
        }
        if let c = cache[app], c.pid == pid, match(c.list) { return c.list }
        cache[app] = nil
        if let at = missedAt[app], Date().timeIntervalSince(at) < 10 { return nil }
        let a = AXUIElementCreateApplication(pid)
        var windows: [AXUIElement] = attr(a, kAXWindowsAttribute) ?? []
        if let m: AXUIElement = attr(a, kAXMainWindowAttribute) { windows.insert(m, at: 0) }
        for w in windows {
            if let l = find(w, limit: limit, match) {
                cache[app] = (pid, l)
                missedAt[app] = nil
                return l
            }
        }
        missedAt[app] = Date()
        return nil
    }

    public func typingRows(messages: Bool, whatsApp: Bool) -> (rows: [TypingRow], read: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        var rows: [TypingRow] = []
        var read = Set<String>()
        if messages, let l = list("messages", bundle: messagesBundleID, limit: 4000, isMessagesList) {
            read.insert("messages")
            for row in children(l) {
                let d = label(row)
                if let who = ChatListTyping.typing(label: d, phrases: messagesPhrases) { rows.append(TypingRow(app: "messages", label: d, who: who)) }
            }
        }
        if whatsApp, let l = list("whatsapp", bundle: whatsAppBundleID, limit: 400, isWhatsAppList) {
            read.insert("whatsapp")
            for row in children(l) where role(row) == kAXButtonRole {
                // The row's name is its label; its subtitle (the last message, or a typing phrase)
                // and time are its value: "Lena is typing..., 16:51" (probed on WhatsApp 26.48).
                let d = label(row)
                var texts = [text(row, kAXValueAttribute)].filter { !$0.isEmpty }
                if texts.isEmpty {
                    // A WhatsApp that keeps the subtitle in texts inside the row.
                    var queue = children(row)
                    var seen = 0
                    while !queue.isEmpty, seen < 16 {
                        let el = queue.removeFirst()
                        seen += 1
                        for t in [text(el, kAXValueAttribute), text(el, kAXDescriptionAttribute)] where !t.isEmpty { texts.append(t) }
                        queue.append(contentsOf: children(el))
                    }
                }
                if let who = ChatListTyping.typing(label: d, texts: texts, phrases: whatsAppPhrases) { rows.append(TypingRow(app: "whatsapp", label: d, who: who)) }
            }
        }
        return (rows, read)
    }
}
#endif
