import Foundation

/// What agent needs to find a chat in Messages. serve fills it from chat.db (agent can't read it).
public struct ChatTarget: Equatable {
    public var guid: String           // chat.db guid, e.g. "any;-;+14155550142"
    public var identifier: String     // chat_identifier: a handle, or "chat123…" for groups
    public var isGroup: Bool
    public var service: String        // iMessage | SMS | RCS
    public var handles: [String]

    public init(guid: String, identifier: String, isGroup: Bool, service: String, handles: [String]) {
        self.guid = guid; self.identifier = identifier; self.isGroup = isGroup; self.service = service; self.handles = handles
    }

    public var json: JSON {
        .object([("guid", .string(guid)), ("identifier", .string(identifier)), ("is_group", .bool(isGroup)),
                 ("service", .string(service)), ("handles", .array(handles.map(JSON.string)))])
    }

    public init?(json: JSON?) {
        guard let j = json, let g = j["guid"]?.string, let i = j["identifier"]?.string else { return nil }
        guid = g; identifier = i
        isGroup = j["is_group"]?.bool ?? false
        service = j["service"]?.string ?? "iMessage"
        handles = j["handles"]?.array?.compactMap { $0.string } ?? []
    }

    /// AppleScript chat ids to try, most likely first. Tahoe's chat.db uses "any;" where
    /// AppleScript historically used the service name.
    public var appleScriptIDs: [String] {
        var ids = [guid]
        let sep = isGroup ? ";+;" : ";-;"
        for svc in [service, "iMessage", "SMS", "RCS", "any"] {
            let id = svc + sep + identifier
            if !ids.contains(id) { ids.append(id) }
        }
        return ids
    }
}

/// The write methods and their capability states (docs/protocol.md, `hello`).
public enum Capability {
    public static let writeMethods = ["send.text", "send.file", "react", "reply", "edit", "unsend", "chat.markRead", "typing.set"]
    public static let richMethods = ["react", "reply", "edit", "unsend", "chat.markRead", "typing.set"]
    public static let states: Set<String> = ["ok", "locked", "no_grant", "messages_down", "agent_down", "unknown", "not_built"]

    public static func all(_ state: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: writeMethods.map { ($0, state) })
    }

    public static func json(_ caps: [String: String]) -> JSON {
        .object(writeMethods.map { ($0, .string(caps[$0] ?? "unknown")) })
    }

    public static func parse(_ j: JSON?) -> [String: String]? {
        guard let o = j?.object else { return nil }
        var out: [String: String] = [:]
        for (k, v) in o { if let s = v.string { out[k] = s } }
        return out
    }
}

/// What agent can observe about the GUI session without prompting for anything.
public struct SessionState: Equatable {
    public enum Automation: String { case granted, denied, notDetermined, messagesNotRunning, unknown }

    public var onConsole: Bool         // the user's session owns the screen (not fast-user-switched away)
    public var screenLocked: Bool
    public var messagesRunning: Bool
    public var accessibilityTrusted: Bool
    public var automation: Automation

    public init(onConsole: Bool, screenLocked: Bool, messagesRunning: Bool, accessibilityTrusted: Bool, automation: Automation) {
        self.onConsole = onConsole; self.screenLocked = screenLocked; self.messagesRunning = messagesRunning
        self.accessibilityTrusted = accessibilityTrusted; self.automation = automation
    }

    public var json: JSON {
        .object([("on_console", .bool(onConsole)), ("screen_locked", .bool(screenLocked)), ("messages_running", .bool(messagesRunning)),
                 ("accessibility_trusted", .bool(accessibilityTrusted)), ("automation", .string(automation.rawValue))])
    }
}

extension Capability {
    /// Honest capability states from the session:
    /// - sends go through AppleScript: they need the Automation grant and Messages. Whether they
    ///   work while the screen is locked is untested (Q6), so a locked screen reports "unknown".
    /// - rich actions drive Messages' UI: they need Accessibility, Messages, and an unlocked
    ///   console session that is ours. Without the grant they say no_grant even while locked.
    public static func compute(_ s: SessionState, richBuilt: Bool) -> [String: String] {
        var caps: [String: String] = [:]
        let send: String
        switch s.automation {
        case .denied, .notDetermined: send = "no_grant"
        case .messagesNotRunning: send = "messages_down"
        case .unknown: send = "unknown"
        case .granted:
            if !s.messagesRunning { send = "messages_down" }
            else if s.screenLocked || !s.onConsole { send = "unknown" }
            else { send = "ok" }
        }
        caps["send.text"] = send
        caps["send.file"] = send
        let rich: String
        // A missing grant comes before a locked screen: AXIsProcessTrusted reads the same
        // while locked, and unlocking alone wouldn't make these work.
        if !richBuilt { rich = "not_built" }
        else if !s.accessibilityTrusted { rich = "no_grant" }
        else if !s.onConsole || s.screenLocked { rich = "locked" }
        else if !s.messagesRunning { rich = "messages_down" }
        else { rich = "ok" }
        for m in richMethods { caps[m] = rich }
        return caps
    }
}

/// Plain sends. On the Mac: Messages' AppleScript `send`.
public protocol MessageSender {
    func sendText(_ chat: ChatTarget, text: String) throws
    func sendFile(_ chat: ChatTarget, path: String) throws
}

/// Rich actions, behind one interface so either the Accessibility route (built now) or a
/// private-API helper in a Messages VM can fill them in.
public protocol RichActions: AnyObject {
    var isBuilt: Bool { get }
    func react(_ chat: ChatTarget, guid: String, part: Int, kind: String, emoji: String?, remove: Bool) throws
    func reply(_ chat: ChatTarget, guid: String, part: Int, text: String) throws
    func edit(_ chat: ChatTarget, guid: String, part: Int, text: String) throws
    func unsend(_ chat: ChatTarget, guid: String, part: Int) throws
    func markRead(_ chat: ChatTarget) throws
    func setTyping(_ chat: ChatTarget, on: Bool) throws
    /// Whether the chat open in Messages shows the other side typing; nil if unknown.
    func typingStatus() -> (chat: String?, active: Bool)?
}

public final class NotBuiltRichActions: RichActions {
    public init() {}
    public var isBuilt: Bool { false }
    func no() -> BanterError { BanterError("unavailable", "rich actions aren't built into this banterd", reason: "not_built") }
    public func react(_ chat: ChatTarget, guid: String, part: Int, kind: String, emoji: String?, remove: Bool) throws { throw no() }
    public func reply(_ chat: ChatTarget, guid: String, part: Int, text: String) throws { throw no() }
    public func edit(_ chat: ChatTarget, guid: String, part: Int, text: String) throws { throw no() }
    public func unsend(_ chat: ChatTarget, guid: String, part: Int) throws { throw no() }
    public func markRead(_ chat: ChatTarget) throws { throw no() }
    public func setTyping(_ chat: ChatTarget, on: Bool) throws { throw no() }
    public func typingStatus() -> (chat: String?, active: Bool)? { nil }
}

// MARK: - The Accessibility route, against an abstract Messages UI

/// Deep links Messages opens without stealing focus (as Beeper's platform-imessage does).
public enum MessagesLink: Equatable {
    case message(guid: String, part: Int)
    case chat(ChatTarget)

    public var url: String {
        var c = URLComponents()
        c.scheme = "imessage"
        c.path = "open"
        switch self {
        case .message(let guid, let part):
            c.queryItems = [URLQueryItem(name: "message-guid", value: "p:\(part)/\(guid)")]
        case .chat(let t):
            if t.isGroup {
                c.queryItems = [URLQueryItem(name: "groupid", value: t.identifier)]
            } else {
                c.queryItems = [URLQueryItem(name: "address", value: t.handles.first ?? t.identifier)]
            }
        }
        return c.url?.absoluteString ?? "imessage://open"
    }
}

/// The handful of things the actions need from Messages' accessibility tree. AXMessagesUI
/// implements it on the Mac; tests use a fake.
public protocol MessagesUI: AnyObject {
    associatedtype Element
    func open(_ link: MessagesLink) throws
    /// The bubble a message deep link selected, once it is selected and on screen.
    func selectedMessageCell(timeout: TimeInterval) throws -> Element
    func actionNames(_ el: Element) -> [String]
    func perform(_ el: Element, action: String) throws
    func showMenu(_ el: Element) throws
    func menuItem(identifier: String, timeout: TimeInterval) throws -> Element
    /// The tapback picker's button for a reaction id (heart, thumbsUp, … or an emoji).
    func tapbackButton(id: String, timeout: TimeInterval) throws -> Element
    func isSelected(_ el: Element) -> Bool
    func press(_ el: Element) throws
    func bodyField(timeout: TimeInterval) throws -> Element
    func focusedTextField(timeout: TimeInterval) throws -> Element
    func value(_ el: Element) -> String
    func setValue(_ el: Element, _ s: String) throws
    func pressReturn(in el: Element) throws
    func selectedConversationActions() throws -> [String]
    func performOnSelectedConversation(action: String) throws
    func cancelOverlays()
    func transcriptShowsTyping() -> Bool?
    func selectedChatTitle() -> String?
    func sleep(_ seconds: TimeInterval)
}

/// Localized action titles, read from ChatKit on the Mac; English defaults elsewhere.
public struct MessagesStrings {
    public var react = ["React", "Tapback…"]
    public var reply = "Reply"
    public var undoSend = "Undo Send"
    public var edit = "Edit"
    public var markAsRead = "Mark as Read"
    public var markAsUnread = "Mark as Unread"
    public var addEmojiTapback = "Add Emoji as Tapback"
    public var directTapback: [String: String] = [
        "love": "Heart", "like": "Thumbs up", "dislike": "Thumbs down",
        "laugh": "Ha ha!", "emphasize": "Exclamation mark", "question": "Question mark",
    ]
    public init() {}
}

/// The Accessibility route, following Beeper's targeting: open the message by GUID and part,
/// take the selected bubble, use its own actions; one at a time; the Mac's draft is kept.
public final class UIRichActions<UI: MessagesUI>: RichActions {
    let ui: UI
    let strings: MessagesStrings
    let queue = DispatchQueue(label: "banterd.ui-actions")
    /// The chat agent last opened, and the title Messages showed for it, so typing is only
    /// reported for the chat banter is looking at.
    var lastOpened: (guid: String, title: String?)?

    public init(ui: UI, strings: MessagesStrings = MessagesStrings()) {
        self.ui = ui
        self.strings = strings
    }

    public var isBuilt: Bool { true }

    static var tapbackIDs: [String: String] { TapbackIDs.map }
}

enum TapbackIDs {
    static let map = ["love": "heart", "like": "thumbsUp", "dislike": "thumbsDown",
                             "laugh": "ha", "emphasize": "exclamation", "question": "questionMark"]
}

extension UIRichActions {

    func serialized<T>(_ body: () throws -> T) throws -> T {
        try queue.sync {
            defer { ui.cancelOverlays() }
            return try body()
        }
    }

    func fail(_ m: String) -> BanterError { BanterError("internal", "Messages UI: \(m)") }

    func action(_ el: UI.Element, titled titles: [String]) -> String? {
        let names = ui.actionNames(el)
        for t in titles {
            if let n = names.first(where: { $0 == t || $0.hasPrefix("Name:\(t)\n") || $0 == "Name:\(t)" }) { return n }
        }
        return nil
    }

    /// Opens the message and returns its bubble, keeping the chat's draft as it was.
    func openChat(_ chat: ChatTarget) throws {
        try ui.open(.chat(chat))
        ui.sleep(0.3)
        lastOpened = (chat.guid, ui.selectedChatTitle())
    }

    func withMessage<T>(_ chat: ChatTarget, guid: String, part: Int, _ body: (UI.Element) throws -> T) throws -> T {
        try openChat(chat)
        let field = try? ui.bodyField(timeout: 1.5)
        let draft = field.map { ui.value($0) }
        try ui.open(.message(guid: guid, part: part))
        let cell = try ui.selectedMessageCell(timeout: 2)
        let result = try body(cell)
        if let draft, let f = try? ui.bodyField(timeout: 1), ui.value(f) != draft {
            try? ui.setValue(f, draft)
        }
        return result
    }

    public func react(_ chat: ChatTarget, guid: String, part: Int, kind: String, emoji: String?, remove: Bool) throws {
        guard Reactions.kinds.contains(kind), kind != "sticker" else {
            throw BanterError("bad_request", "can't send a \(kind) reaction")
        }
        try serialized {
            try withMessage(chat, guid: guid, part: part) { cell in
                if kind != "emoji", !remove, let title = strings.directTapback[kind], let a = action(cell, titled: [title]) {
                    try ui.perform(cell, action: a)
                    return
                }
                if kind == "emoji" {
                    guard let emoji, !emoji.isEmpty else { throw BanterError("bad_request", "emoji reaction needs emoji") }
                    if !remove { throw BanterError("unavailable", "adding a custom emoji tapback isn't built yet", reason: "not_built") }
                }
                guard let a = action(cell, titled: strings.react) else { throw fail("no React action on the bubble") }
                try ui.perform(cell, action: a)
                ui.sleep(0.75) // the picker animates in
                let id = kind == "emoji" ? (emoji ?? "") : (Self.tapbackIDs[kind] ?? kind)
                let button = try ui.tapbackButton(id: id, timeout: 1.5)
                let want = !remove
                if ui.isSelected(button) != want {
                    try ui.press(button)
                    ui.sleep(0.2)
                    guard ui.isSelected(button) == want else { throw fail("the tapback didn't change") }
                }
            }
        }
    }

    public func reply(_ chat: ChatTarget, guid: String, part: Int, text: String) throws {
        guard !text.isEmpty else { throw BanterError.bad("empty reply") }
        try serialized {
            try withMessage(chat, guid: guid, part: part) { cell in
                guard let a = action(cell, titled: [strings.reply]) else { throw fail("no Reply action on the bubble") }
                try ui.perform(cell, action: a)
                ui.sleep(0.4)
                let field = try ui.focusedTextField(timeout: 1.5)
                try ui.setValue(field, text)
                try ui.pressReturn(in: field)
            }
        }
    }

    public func edit(_ chat: ChatTarget, guid: String, part: Int, text: String) throws {
        guard !text.isEmpty else { throw BanterError.bad("empty edit") }
        try serialized {
            try withMessage(chat, guid: guid, part: part) { cell in
                if let a = action(cell, titled: [strings.edit]) {
                    try ui.perform(cell, action: a)
                } else {
                    try ui.showMenu(cell)
                    let item = try ui.menuItem(identifier: "edit", timeout: 1)
                    try ui.press(item)
                }
                ui.sleep(0.4)
                let field = try ui.focusedTextField(timeout: 1.5)
                try ui.setValue(field, text)
                ui.sleep(0.25) // Messages ignores Return right after the edit field opens
                try ui.pressReturn(in: field)
            }
        }
    }

    public func unsend(_ chat: ChatTarget, guid: String, part: Int) throws {
        try serialized {
            try withMessage(chat, guid: guid, part: part) { cell in
                guard let a = action(cell, titled: [strings.undoSend]) else {
                    throw BanterError("refused", "Messages doesn't offer Undo Send for this message")
                }
                try ui.perform(cell, action: a)
            }
        }
    }

    public func markRead(_ chat: ChatTarget) throws {
        try serialized {
            try openChat(chat)
            let actions = try ui.selectedConversationActions()
            if let a = actions.first(where: { $0.hasPrefix("Name:\(strings.markAsRead)") || $0 == strings.markAsRead }) {
                try ui.performOnSelectedConversation(action: a)
            } else if actions.contains(where: { $0.hasPrefix("Name:\(strings.markAsUnread)") || $0 == strings.markAsUnread }) {
                return // already read
            } else {
                throw fail("no Mark as Read action on the conversation")
            }
        }
    }

    /// Typing goes through the composer: a single space starts the indicator, clearing it stops.
    /// A draft already in the field is never touched.
    public func setTyping(_ chat: ChatTarget, on: Bool) throws {
        try serialized {
            try openChat(chat)
            let field = try ui.bodyField(timeout: 1.5)
            let current = ui.value(field)
            if on {
                if current.isEmpty { try ui.setValue(field, " ") }
            } else if current == " " {
                try ui.setValue(field, "")
            }
        }
    }

    public func typingStatus() -> (chat: String?, active: Bool)? {
        queue.sync { () -> (chat: String?, active: Bool)? in
            guard let opened = lastOpened, let t = ui.transcriptShowsTyping() else { return nil }
            guard ui.selectedChatTitle() == opened.title else { return (nil, false) }
            return (opened.guid, t)
        }
    }
}
