#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public let messagesBundleID = "com.apple.MobileSMS"

/// Reads the GUI session's state. Nothing here prompts: AEDeterminePermissionToAutomateTarget
/// is called with askUserIfNeeded = false and AXIsProcessTrusted never asks.
public enum MacSession {
    public static func current() -> SessionState {
        var onConsole = false
        var locked = false
        if let d = CGSessionCopyCurrentDictionary() as? [String: Any] {
            onConsole = (d[kCGSessionOnConsoleKey as String] as? Bool) ?? false
            locked = (d["CGSSessionScreenIsLocked"] as? Bool) ?? false
        }
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: messagesBundleID).isEmpty
        let whatsApp = !NSRunningApplication.runningApplications(withBundleIdentifier: whatsAppBundleID).isEmpty
        return SessionState(onConsole: onConsole, screenLocked: locked, messagesRunning: running,
                            accessibilityTrusted: AXIsProcessTrusted(), automation: automation(running: running),
                            whatsAppRunning: whatsApp)
    }

    /// The only code that prompts, run by `banterd grants` through the agent: shows macOS's
    /// Accessibility prompt (it opens System Settings) and the "control Messages" prompt, which
    /// waits for an answer. Messages must be running for the second.
    public static func requestGrants() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        let target = NSAppleEventDescriptor(bundleIdentifier: messagesBundleID)
        if let desc = target.aeDesc {
            let wildcard: AEEventClass = 0x2A2A_2A2A
            _ = AEDeterminePermissionToAutomateTarget(desc, wildcard, wildcard, true)
        }
    }

    static func automation(running: Bool) -> SessionState.Automation {
        guard running else { return .messagesNotRunning }
        let target = NSAppleEventDescriptor(bundleIdentifier: messagesBundleID)
        guard let desc = target.aeDesc else { return .unknown }
        let wildcard: AEEventClass = 0x2A2A_2A2A // '****'
        let status = AEDeterminePermissionToAutomateTarget(desc, wildcard, wildcard, false)
        switch status {
        case 0: return .granted
        case -1743: return .denied            // errAEEventNotPermitted
        case -1744: return .notDetermined     // errAEEventWouldRequireUserConsent
        case -600: return .messagesNotRunning // procNotFound
        default: return .unknown
        }
    }
}

/// Sends through Messages' own AppleScript dictionary, calling handlers with real parameters
/// (an Apple event), so no text is ever spliced into script source.
public final class AppleScriptSender: MessageSender {
    static let source = """
    on sendTextToChat(chatId, msg)
        tell application id "com.apple.MobileSMS"
            send msg to chat id chatId
        end tell
    end sendTextToChat

    on sendFileToChat(chatId, p)
        set f to POSIX file p
        tell application id "com.apple.MobileSMS"
            send f to chat id chatId
        end tell
    end sendFileToChat

    on sendTextToHandle(h, svc, msg)
        tell application id "com.apple.MobileSMS"
            if svc is "SMS" then
                set acct to first account whose service type is SMS
            else
                set acct to first account whose service type is iMessage
            end if
            send msg to participant h of acct
        end tell
    end sendTextToHandle

    on sendFileToHandle(h, svc, p)
        set f to POSIX file p
        tell application id "com.apple.MobileSMS"
            if svc is "SMS" then
                set acct to first account whose service type is SMS
            else
                set acct to first account whose service type is iMessage
            end if
            send f to participant h of acct
        end tell
    end sendFileToHandle
    """

    private var script: NSAppleScript?

    public init() {}

    func compiled() throws -> NSAppleScript {
        if let s = script { return s }
        guard let s = NSAppleScript(source: Self.source) else { throw BanterError("internal", "AppleScript didn't load") }
        var err: NSDictionary?
        guard s.compileAndReturnError(&err) else {
            throw BanterError("internal", "AppleScript didn't compile: \(err ?? [:])")
        }
        script = s
        return s
    }

    /// Returns the AppleScript error number, or nil on success.
    func call(_ handler: String, _ args: [String]) throws -> Int? {
        let s = try compiled()
        let params = NSAppleEventDescriptor.list()
        for (i, a) in args.enumerated() { params.insert(NSAppleEventDescriptor(string: a), at: i + 1) }
        let target = NSAppleEventDescriptor(processIdentifier: ProcessInfo.processInfo.processIdentifier)
        let event = NSAppleEventDescriptor(eventClass: 0x6173_6372 /* 'ascr' */, eventID: 0x7073_6272 /* 'psbr' */,
                                           targetDescriptor: target, returnID: -1 /* kAutoGenerateReturnID */,
                                           transactionID: 0 /* kAnyTransactionID */)
        event.setDescriptor(NSAppleEventDescriptor(string: handler.lowercased()), forKeyword: 0x736E_616D /* 'snam' */)
        event.setParam(params, forKeyword: 0x2D2D_2D2D /* keyDirectObject '----' */)
        var err: NSDictionary?
        _ = s.executeAppleEvent(event, error: &err)
        guard let err else { return nil }
        return (err[NSAppleScript.errorNumber] as? Int) ?? -1
    }

    func mapError(_ code: Int, _ what: String) -> BanterError {
        switch code {
        case -1743, -1744: return BanterError("unavailable", "banterd agent isn't allowed to control Messages", reason: "no_grant")
        case -600, -609, -903: return BanterError("unavailable", "Messages isn't running", reason: "messages_down")
        default: return BanterError("internal", "Messages refused to \(what) (AppleScript error \(code))")
        }
    }

    func send(_ chat: ChatTarget, chatHandler: String, handleHandler: String, payload: String, what: String) throws {
        var last = -1728
        for id in chat.appleScriptIDs {
            guard let code = try call(chatHandler, [id, payload]) else { return }
            last = code
            // -1728/-1719: no such chat id; try the next spelling. Anything else is final.
            guard code == -1728 || code == -1719 || code == -1700 else { throw mapError(code, what) }
        }
        if !chat.isGroup, let h = chat.handles.first {
            guard let code = try call(handleHandler, [h, chat.service, payload]) else { return }
            last = code
        }
        throw mapError(last, what)
    }

    public func sendText(_ chat: ChatTarget, text: String) throws {
        try send(chat, chatHandler: "sendTextToChat", handleHandler: "sendTextToHandle", payload: text, what: "send text")
    }

    public func sendFile(_ chat: ChatTarget, path: String) throws {
        try send(chat, chatHandler: "sendFileToChat", handleHandler: "sendFileToHandle", payload: path, what: "send a file")
    }
}

/// Messages' accessibility tree, as Beeper's platform-imessage (MIT) reads it on Tahoe.
public final class AXMessagesUI: MessagesUI {
    public typealias Element = AXUIElement
    let newMessageTitle: String
    let toLabel: String
    let typingStrings: [String]
    let typingWithNamePrefix: String?
    let replyTranscriptLabel: String?

    public init(strings: [String: String] = [:], messages: MessagesStrings = MessagesStrings()) {
        newMessageTitle = messages.newMessage
        toLabel = messages.to
        typingStrings = [strings["contact.typing.message"]].compactMap { $0 }
        typingWithNamePrefix = strings["contact.typing.message.with.name"].map { $0.components(separatedBy: "%@").first ?? "" }
        replyTranscriptLabel = strings["group.reply.collection"]
    }

    var pid: pid_t? { NSRunningApplication.runningApplications(withBundleIdentifier: messagesBundleID).first?.processIdentifier }

    func app() throws -> AXUIElement {
        guard let pid else { throw BanterError("unavailable", "Messages isn't running", reason: "messages_down") }
        return AXUIElementCreateApplication(pid)
    }

    func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }

    func children(_ el: AXUIElement) -> [AXUIElement] { attr(el, kAXChildrenAttribute) ?? [] }
    func identifier(_ el: AXUIElement) -> String? { attr(el, "AXIdentifier") }
    func role(_ el: AXUIElement) -> String? { attr(el, kAXRoleAttribute) }
    func desc(_ el: AXUIElement) -> String? { attr(el, kAXDescriptionAttribute) }

    func mainWindow() throws -> AXUIElement {
        let a = try app()
        if let w: AXUIElement = attr(a, kAXMainWindowAttribute) { return w }
        if let ws: [AXUIElement] = attr(a, kAXWindowsAttribute), let w = ws.first { return w }
        throw BanterError("internal", "Messages has no window")
    }

    /// Breadth-first search, bounded so a huge transcript can't stall the agent.
    func find(_ root: AXUIElement, limit: Int = 4000, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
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

    func poll<T>(_ timeout: TimeInterval, _ what: String, _ body: () -> T?) throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let v = body() { return v }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        throw BanterError("internal", "Messages UI: \(what) not found")
    }

    public func open(_ link: MessagesLink) throws {
        guard let url = URL(string: link.url) else { throw BanterError.bad("bad link") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        let sem = DispatchSemaphore(value: 0)
        var failure: Error?
        NSWorkspace.shared.open(url, configuration: config) { _, err in failure = err; sem.signal() }
        guard sem.wait(timeout: .now() + 5) == .success else { throw BanterError("internal", "Messages didn't open the link") }
        if let failure { throw BanterError("internal", "Messages didn't open the link: \(failure)") }
        Thread.sleep(forTimeInterval: 0.25)
    }

    func transcript(reply: Bool) -> AXUIElement? {
        guard let w = try? mainWindow() else { return nil }
        return find(w) { el in
            guard identifier(el) == "TranscriptCollectionView" else { return false }
            let isReply = replyTranscriptLabel != nil && desc(el) == replyTranscriptLabel
            return isReply == reply
        }
    }

    public func selectedMessageCell(timeout: TimeInterval) throws -> AXUIElement {
        try poll(timeout, "the selected message") {
            guard let t = transcript(reply: false) else { return nil }
            for cell in children(t) {
                if let first = children(cell).first, (attr(first, kAXSelectedAttribute) as Bool?) == true { return first }
            }
            return nil
        }
    }

    public func actionNames(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success, let n = names as? [String] else { return [] }
        return n
    }

    /// AXError's name, so a log line says what Accessibility refused.
    static func name(_ e: AXError) -> String {
        let names: [Int32: String] = [
            -25200: "failure", -25201: "illegalArgument", -25202: "invalidUIElement", -25203: "invalidUIElementObserver",
            -25204: "cannotComplete", -25205: "attributeUnsupported", -25206: "actionUnsupported",
            -25207: "notificationUnsupported", -25208: "notImplemented", -25211: "apiDisabled", -25212: "noValue",
            -25213: "parameterizedAttributeUnsupported", -25214: "notEnoughPrecision",
        ]
        return "AXError \(names[e.rawValue] ?? "unknown") (\(e.rawValue))"
    }

    public func perform(_ el: AXUIElement, action: String) throws {
        let r = AXUIElementPerformAction(el, action as CFString)
        guard r == .success else { throw BanterError("internal", "Messages UI: the action was refused: \(Self.name(r))") }
    }

    public func showMenu(_ el: AXUIElement) throws { try perform(el, action: kAXShowMenuAction) }

    public func menuItem(identifier id: String, timeout: TimeInterval) throws -> AXUIElement {
        try poll(timeout, "menu item \(id)") {
            guard let a = try? app() else { return nil }
            return find(a) { identifier($0) == id && (role($0) == kAXMenuItemRole || role($0) == kAXButtonRole) }
        }
    }

    func title(_ el: AXUIElement) -> String? { attr(el, kAXTitleAttribute) }

    /// Open menus outside the menu bar: a bubble's context menu.
    func openMenus() -> [AXUIElement] {
        guard let a = try? app() else { return [] }
        var out: [AXUIElement] = []
        var queue = children(a)
        var seen = 0
        while !queue.isEmpty, seen < 4000 {
            let el = queue.removeFirst()
            seen += 1
            let r = role(el)
            if r == kAXMenuBarRole { continue }
            if r == kAXMenuRole { out.append(el); continue }
            queue.append(contentsOf: children(el))
        }
        return out
    }

    public func menuItem(titled titles: [String], timeout: TimeInterval) throws -> AXUIElement {
        let want = Set(titles.map(ActionTitle.bare))
        return try poll(timeout, "menu item \(titles.first ?? "")") {
            for m in openMenus() {
                if let it = find(m, limit: 400, { role($0) == kAXMenuItemRole && want.contains(ActionTitle.bare(title($0) ?? "")) }) { return it }
            }
            return nil
        }
    }

    /// The reply view: a transcript Messages labels "Reply transcript" (ChatKit's
    /// group.reply.collection), shown over the chat's own while replying.
    func replyView() -> AXUIElement? {
        if let t = transcript(reply: true) { return t }
        guard let w = try? mainWindow() else { return nil }
        let label = replyTranscriptLabel ?? "Reply transcript"
        return find(w, limit: 400) { desc($0) == label }
    }

    public func replyViewIsOpen() -> Bool { replyView() != nil }

    public func tapbackButton(id: String, timeout: TimeInterval) throws -> AXUIElement {
        try poll(timeout, "tapback \(id)") {
            guard let a = try? app(), let picker = find(a, { identifier($0) == "TapbackPickerCollectionView" }) else { return nil }
            return children(picker).first { identifier($0) == id }
        }
    }

    public func isSelected(_ el: AXUIElement) -> Bool { (attr(el, kAXSelectedAttribute) as Bool?) ?? false }

    public func press(_ el: AXUIElement) throws { try perform(el, action: kAXPressAction) }

    public func bodyField(timeout: TimeInterval) throws -> AXUIElement {
        try poll(timeout, "the message field") {
            guard let w = try? mainWindow() else { return nil }
            return find(w) { identifier($0) == "messageBodyField" }
        }
    }

    public func focusedTextField(timeout: TimeInterval) throws -> AXUIElement {
        try poll(timeout, "the focused text field") {
            guard let a = try? app(), let el: AXUIElement = attr(a, kAXFocusedUIElementAttribute) else { return nil }
            let r = role(el)
            return (r == kAXTextAreaRole || r == kAXTextFieldRole) ? el : nil
        }
    }

    public func value(_ el: AXUIElement) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) == .success, let v else { return "" }
        if let s = v as? String { return s }
        if let a = v as? NSAttributedString { return a.string }
        return ""
    }

    public func placeholder(_ el: AXUIElement) -> String {
        (attr(el, "AXPlaceholderValue") as String?) ?? ""
    }

    public func setValue(_ el: AXUIElement, _ s: String) throws {
        let r = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, s as CFString)
        guard r == .success else { throw BanterError("internal", "Messages UI: couldn't set the field: \(Self.name(r))") }
    }

    public func pressReturn(in el: AXUIElement) throws {
        _ = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard let pid else { throw BanterError("unavailable", "Messages isn't running", reason: "messages_down") }
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false)
        down?.postToPid(pid)
        up?.postToPid(pid)
    }

    func frame(_ el: AXUIElement) -> CGRect? {
        guard let v: AXValue = attr(el, "AXFrame") else { return nil }
        var r = CGRect.zero
        return AXValueGetValue(v, .cgRect, &r) ? r : nil
    }

    /// Pages the conversation list has been scrolled to bring the selected row into view
    /// (positive: down), so `restoreConversationList` can scroll it back.
    var pagedConversations = 0

    /// The selected conversation's row, in view. The list holds only the rows on screen; for a
    /// selected row scrolled out of view, AXSelectedChildren answers a stand-in that isn't one of
    /// them and offers no actions: placed just below the list when the row is below, with an
    /// infinite frame when it's above, though not always. So the list is paged toward it, a page
    /// at a time, and the other way if 5 pages don't bring it.
    func selectedConversation() throws -> AXUIElement {
        let list = try poll(1.5, "the conversation list") { () -> AXUIElement? in
            guard let w = try? mainWindow() else { return nil }
            return find(w) { identifier($0) == "ConversationList" }
        }
        func inView() -> AXUIElement? {
            let rows = children(list)
            if let row = rows.first(where: { isSelected($0) }) { return row }
            let selected: [AXUIElement]? = attr(list, kAXSelectedChildrenAttribute)
            if let s = selected?.first, rows.contains(where: { CFEqual($0, s) }) { return s }
            return nil
        }
        if let row = try? poll(0.5, "the selected conversation", inView) { return row }
        let selected: [AXUIElement]? = attr(list, kAXSelectedChildrenAttribute)
        guard let standIn = selected?.first else { throw BanterError("internal", "Messages UI: no conversation is selected") }
        let y = frame(standIn)?.midY ?? .infinity
        let above = !y.isFinite || y < (frame(list)?.minY ?? 0)
        func page(_ up: Bool) -> Bool {
            let rows = children(list)
            guard let row = up ? rows.first : rows.last,
                  AXUIElementPerformAction(row, (up ? "AXScrollUpByPage" : "AXScrollDownByPage") as CFString) == .success else { return false }
            pagedConversations += up ? -1 : 1
            Thread.sleep(forTimeInterval: 0.2)
            return true
        }
        // The stand-in's place is only a guess at the way: a short look that way, then a long one
        // the other.
        for (up, limit) in [(above, 5), (!above, 15)] {
            var moved = 0
            while moved < limit {
                if let row = inView() { return row }
                guard page(up) else { break }
                moved += 1
            }
            if let row = inView() { return row }
            for _ in 0..<moved { _ = page(!up) }
        }
        throw BanterError("internal", "Messages UI: the selected conversation isn't in the list")
    }

    public func selectedConversationActions() throws -> [String] { actionNames(try selectedConversation()) }

    public func performOnSelectedConversation(action: String) throws {
        try perform(try selectedConversation(), action: action)
    }

    public func restoreConversationList() {
        defer { pagedConversations = 0 }
        guard pagedConversations != 0, let w = try? mainWindow(), let list = find(w, { identifier($0) == "ConversationList" }) else { return }
        let back = pagedConversations > 0 ? "AXScrollUpByPage" : "AXScrollDownByPage"
        for _ in 0..<abs(pagedConversations) {
            let rows = children(list)
            guard let row = pagedConversations > 0 ? rows.first : rows.last else { return }
            _ = AXUIElementPerformAction(row, back as CFString)
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    public func cancelOverlays() {
        for m in openMenus() { _ = AXUIElementPerformAction(m, kAXCancelAction as CFString) }
        // The tapback picker closes itself once a tapback is pressed; one left open (the tapback
        // was already as asked, or a press failed) covers the whole window until cancelled.
        if let a = try? app(), let picker = find(a, limit: 400, { identifier($0) == "TapbackPickerCollectionView" }) {
            _ = AXUIElementPerformAction(picker, kAXCancelAction as CFString)
        }
        if let t = replyView() { _ = AXUIElementPerformAction(t, kAXCancelAction as CFString) }
    }

    public func transcriptShowsTyping() -> Bool? {
        guard let t = transcript(reply: false) else { return nil }
        let cells = children(t).suffix(10)
        return cells.contains { cell in
            guard children(cell).isEmpty, let d = desc(cell) else { return false }
            if typingStrings.contains(d) { return true }
            if let p = typingWithNamePrefix, !p.isEmpty, d.hasPrefix(p) { return true }
            return false
        }
    }

    public func selectedChatTitle() -> String? {
        guard let w = try? mainWindow() else { return nil }
        return attr(w, kAXTitleAttribute)
    }

    public func isFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == messagesBundleID
    }

    public func sleep(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    static func bidiStripped(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{200E}", with: "").replacingOccurrences(of: "\u{200F}", with: "").trimmingCharacters(in: .whitespaces)
    }

    func findAll(_ root: AXUIElement, limit: Int = 600, _ match: (AXUIElement) -> Bool) -> [AXUIElement] {
        var out: [AXUIElement] = []
        var queue = [root]
        var seen = 0
        while !queue.isEmpty, seen < limit {
            let el = queue.removeFirst()
            seen += 1
            if match(el) { out.append(el) }
            queue.append(contentsOf: children(el))
        }
        return out
    }

    /// The New Message row in the conversation list: Messages' own placeholder for a compose that
    /// isn't a chat yet.
    func newMessageRow() -> AXUIElement? {
        guard let w = try? mainWindow(), let list = find(w, { identifier($0) == "ConversationList" }) else { return nil }
        // "New Message", or "New Message, <recipients>" once the To field has someone.
        return find(list, limit: 60) { el in
            for label in [desc(el), title(el), attr(el, kAXValueAttribute) as String?] {
                if let l = label.map(Self.bidiStripped), l == newMessageTitle || l.hasPrefix(newMessageTitle + ",") { return true }
            }
            return false
        }
    }

    public func newMessageIsOpen() -> Bool { newMessageRow() != nil }

    public func composeRecipients() -> [String] {
        guard let w = try? mainWindow(),
              let to = find(w, { identifier($0) == "To:" || (role($0) == kAXTextFieldRole && desc($0) == toLabel) }) else { return [] }
        // The recipients are pop-up buttons beside the To field (or inside it).
        let parent: AXUIElement? = attr(to, kAXParentAttribute)
        var found = findAll(to, limit: 100) { role($0) == kAXPopUpButtonRole }
        if found.isEmpty, let parent { found = findAll(parent, limit: 300) { role($0) == kAXPopUpButtonRole } }
        return found.compactMap { desc($0) ?? title($0) }
    }

    public func label(_ el: AXUIElement) -> String { desc(el) ?? "" }

    public func transcriptBubbles(naming name: String) -> [AXUIElement] {
        guard !name.isEmpty, let t = transcript(reply: false) else { return [] }
        return children(t).compactMap { cell in
            guard let bubble = children(cell).first, label(bubble).contains(name) else { return nil }
            return bubble
        }
    }

    public func bubblesInView() -> [BubbleInView<AXUIElement>] {
        guard let t = transcript(reply: false), let tf = frame(t) else { return [] }
        return children(t).compactMap { cell in
            // A bubble offers actions of its own (tapbacks, Reply…); dates and receipts don't.
            guard let bubble = children(cell).first(where: { actionNames($0).contains { !$0.hasPrefix("AX") } }),
                  let f = frame(bubble), f.maxY > tf.minY, f.minY < tf.maxY else { return nil }
            return BubbleInView(element: bubble, label: label(bubble), offset: Double(f.midY - tf.midY), trailing: f.midX > tf.midX)
        }
    }

    /// Messages' alerts are windows (or sheets on its window) with the title as static text.
    public func alertButton(showing titles: [String]) -> AXUIElement? {
        guard let a = try? app() else { return nil }
        let windows: [AXUIElement] = attr(a, kAXWindowsAttribute) ?? []
        let main: AXUIElement? = attr(a, kAXMainWindowAttribute)
        var candidates: [AXUIElement] = []
        for w in windows {
            if let main, CFEqual(w, main) {
                candidates += children(w).filter { role($0) == kAXSheetRole }
            } else {
                candidates.append(w)
            }
        }
        for c in candidates {
            let texts = findAll(c, limit: 60) { role($0) == kAXStaticTextRole }
                .compactMap { (attr($0, kAXValueAttribute) as String?) ?? desc($0) }
            guard texts.contains(where: { t in titles.contains { Self.bidiStripped(t) == $0 } }) else { continue }
            if let b: AXUIElement = attr(c, kAXDefaultButtonAttribute) { return b }
            return findAll(c, limit: 60) { role($0) == kAXButtonRole }.first
        }
        return nil
    }

    public func discardNewMessage() throws {
        guard let row = newMessageRow() else { return }
        guard let a = ActionTitle.match(actionNames(row), ["trash"]) else {
            throw BanterError("internal", "Messages UI: the New Message offers no trash action")
        }
        try perform(row, action: a)
    }
}

/// Messages' own action titles, from ChatKit's string tables in the user's language, so actions
/// are found by name on non-English Macs too. Falls back to English.
public enum MacStrings {
    static func table(_ path: String, _ table: String) -> (String) -> String? {
        guard let b = Bundle(path: path) else { return { _ in nil } }
        return { key in
            let v = b.localizedString(forKey: key, value: "\u{0}", table: table)
            return v == "\u{0}" || v == key ? nil : v
        }
    }

    public static func load() -> (MessagesStrings, [String: String]) {
        let chat = table("/System/iOSSupport/System/Library/PrivateFrameworks/ChatKit.framework", "ChatKit")
        let ax = table("/System/iOSSupport/System/Library/AccessibilityBundles/ChatKitFramework.axbundle", "Accessibility")
        var s = MessagesStrings()
        if let v = ax("acknowledgments.action.title") { s.react = [v] + (chat("TAPBACK_DETAILS_ELLIPSIS").map { [$0] } ?? []) }
        if let v = ax("balloon.message.reply") { s.reply = v }
        if let v = chat("UNDO_SEND_ACTION") { s.undoSend = v }
        if let v = chat("MARK_AS_READ") { s.markAsRead = v }
        if let v = chat("MARK_AS_UNREAD") { s.markAsUnread = v }
        if let v = chat("ACCESSIBILITY_ADD_EMOJI_TAPBACK") { s.addEmojiTapback = v }
        if let v = chat("NEW_MESSAGE") { s.newMessage = v }
        if let v = chat("TO") { s.to = v }
        let failed = ["TAP_TO_DOWNLOAD_ITEM_FAILED_ALERT_TITLE", "TAP_TO_DOWNLOAD_IMAGE_FAILED_ALERT_TITLE", "TAP_TO_DOWNLOAD_VIDEO_FAILED_ALERT_TITLE"]
            .compactMap { chat($0) }
        if !failed.isEmpty { s.downloadFailed = failed }
        let marks = ["includes.picture", "includes.video", "image.attachment", "video.attachment", "photo.attachment",
                     "live.photo", "audio.message.label", "sticker.unknown"].compactMap { ax($0) }
        if !marks.isEmpty { s.attachmentLabels = Array(Set(marks + s.attachmentLabels)) }
        if let v = ax("attachment.with.type"), let r = v.range(of: "%@") { s.attachedSuffix = String(v[r.upperBound...]) }
        if let v = ax("balloon.message.reply.preview") { s.replyPreview = v }
        for (key, service) in [("MADRID", "iMessage"), ("MESSAGE_SERVICE_TYPE_IMESSAGE", "iMessage"), ("TEXT_MESSAGE_SMS", "SMS"),
                               ("TEXT_MESSAGE", "SMS"), ("TEXT_MESSAGE_RCS", "RCS"), ("5G_MESSAGING", "RCS")] {
            if let v = chat(key) { s.servicePlaceholders[v] = service }
        }
        let direct = ["love": "acknowledgment.type.heart", "like": "acknowledgment.type.thumbs.up",
                      "dislike": "acknowledgment.type.thumbs.down", "laugh": "acknowledgment.type.ha",
                      "emphasize": "acknowledgment.type.exclamation", "question": "acknowledgment.type.question.mark"]
        for (k, key) in direct { if let v = ax(key) { s.directTapback[k] = v } }
        var raw: [String: String] = [:]
        for key in ["contact.typing.message", "contact.typing.message.with.name", "group.reply.collection", "typing.message.bubble.text.unknown.sender"] {
            if let v = ax(key) { raw[key] = v }
        }
        for key in ["ACCESSIBILITY_GROUP_TYPING_LIST_SINGULAR", "ACCESSIBILITY_GROUP_TYPING_LIST_PLURAL"] {
            if let v = chat(key) { raw[key] = v }
        }
        return (s, raw)
    }
}
#endif
