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
    public static let messagesMethods = ["send.text", "send.file", "chat.create", "react", "reply", "edit", "unsend", "chat.markRead", "typing.set",
                                         "attachment.download"]
    /// The same writes on a WhatsApp chat: `whatsapp.` and the method.
    public static let whatsAppMethods = ["send.text", "send.file", "react", "reply", "edit", "unsend", "chat.markRead", "typing.set",
                                         "attachment.download"].map { "whatsapp." + $0 }
    public static let writeMethods = messagesMethods + whatsAppMethods
    /// chat.create drives Messages' New Message window, and attachment.download clicks a bubble in
    /// its transcript, so they need what the rich actions need.
    public static let richMethods = ["chat.create", "react", "reply", "edit", "unsend", "chat.markRead", "typing.set", "attachment.download"]
    /// The WhatsApp writes banterd can do.
    public static let whatsAppBuiltMethods: Set<String> = ["whatsapp.send.text", "whatsapp.send.file", "whatsapp.react", "whatsapp.reply", "whatsapp.chat.markRead"]
    public static let states: Set<String> = ["ok", "locked", "no_grant", "messages_down", "whatsapp_down", "agent_down", "unknown", "not_built"]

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
    public var whatsAppRunning: Bool

    public init(onConsole: Bool, screenLocked: Bool, messagesRunning: Bool, accessibilityTrusted: Bool, automation: Automation,
                whatsAppRunning: Bool = false) {
        self.onConsole = onConsole; self.screenLocked = screenLocked; self.messagesRunning = messagesRunning
        self.accessibilityTrusted = accessibilityTrusted; self.automation = automation; self.whatsAppRunning = whatsAppRunning
    }

    public var json: JSON {
        .object([("on_console", .bool(onConsole)), ("screen_locked", .bool(screenLocked)), ("messages_running", .bool(messagesRunning)),
                 ("accessibility_trusted", .bool(accessibilityTrusted)), ("automation", .string(automation.rawValue)),
                 ("whatsapp_running", .bool(whatsAppRunning))])
    }
}

extension Capability {
    /// Honest capability states from the session:
    /// - sends go through AppleScript: they need the Automation grant and Messages. Whether they
    ///   work while the screen is locked is untested (Q6), so a locked screen reports "unknown".
    /// - rich actions drive Messages' UI: they need Accessibility, Messages, and an unlocked
    ///   console session that is ours. Without the grant they say no_grant even while locked.
    public static func compute(_ s: SessionState, richBuilt: Bool, whatsAppBuilt: Bool = false) -> [String: String] {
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
        // WhatsApp's window, through Accessibility: a send types into its composer.
        let wa: String
        if !whatsAppBuilt { wa = "not_built" }
        else if !s.accessibilityTrusted { wa = "no_grant" }
        else if !s.onConsole || s.screenLocked { wa = "locked" }
        else if !s.whatsAppRunning { wa = "whatsapp_down" }
        else { wa = "ok" }
        for m in whatsAppMethods { caps[m] = whatsAppBuiltMethods.contains(m) ? wa : "not_built" }
        return caps
    }
}

/// Which WhatsApp chat to open, and how to tell it opened: a one-to-one chat by its phone number
/// (WhatsApp's own send link), a group by its name in WhatsApp's chat list.
public struct WhatsAppTarget: Equatable {
    public var phone: String?
    /// The group's name, as WhatsApp's chat list and chat header show it.
    public var group: String?
    /// Your own "Message yourself" chat: its header ends in "(You)".
    public var isSelf: Bool
    /// Names the chat's header may show (one-to-one chats).
    public var names: [String]

    public init(phone: String? = nil, group: String? = nil, isSelf: Bool = false, names: [String] = []) {
        self.phone = phone; self.group = group; self.isSelf = isSelf; self.names = names
    }

    public var json: JSON {
        .object([("phone", .str(phone)), ("group", .str(group)), ("self", .bool(isSelf)), ("names", .array(names.map(JSON.string)))])
    }

    public init?(json p: JSON) {
        phone = p["phone"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        group = p["group"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        guard phone != nil || group != nil else { return nil }
        isSelf = p["self"]?.bool ?? false
        names = p["names"]?.array?.compactMap { $0.string } ?? []
    }
}

/// What agent needs to find a message's bubble in WhatsApp's open chat: its side, the text the
/// bubble shows (a caption for a photo), its kind, and which of the bubbles with that text and
/// side it is, counted from the newest (0).
public struct WhatsAppHint: Equatable {
    public var fromMe: Bool
    public var text: String?
    public var kind: String
    public var fromEnd: Int

    public init(fromMe: Bool, text: String?, kind: String, fromEnd: Int = 0) {
        self.fromMe = fromMe; self.text = text; self.kind = kind; self.fromEnd = fromEnd
    }

    public var json: JSON {
        .object([("from_me", .bool(fromMe)), ("text", .str(text)), ("kind", .string(kind)), ("from_end", .int(Int64(fromEnd)))])
    }

    public init?(json: JSON?) {
        guard let j = json, let k = j["kind"]?.string else { return nil }
        fromMe = j["from_me"]?.bool ?? false
        text = j["text"]?.string
        kind = k
        fromEnd = Int(j["from_end"]?.int ?? 0)
    }
}

/// WhatsApp's reactions are emoji. banter's six tapback keys map to the nearest of WhatsApp's:
/// love ❤️, like 👍, dislike 👎 (not among WhatsApp's quick six: from its emoji picker), laugh 😂,
/// emphasize (‼) 😮, question (?) 🙏.
public enum WhatsAppReactions {
    public static let forKind: [String: String] = ["love": "❤️", "like": "👍", "dislike": "👎", "laugh": "😂", "emphasize": "😮", "question": "🙏"]
    /// WhatsApp's quick reactions, in its tray's order.
    public static let quick = ["👍", "❤️", "😂", "😮", "😢", "🙏"]

    /// Emoji compared without variation selectors (❤ and ❤️ are the same reaction).
    public static func same(_ a: String, _ b: String) -> Bool { bare(a) == bare(b) }
    public static func bare(_ s: String) -> String { String(s.unicodeScalars.filter { $0.value != 0xFE0F && $0.value != 0xFE0E }.map(Character.init)) }
}

/// WhatsApp for Mac, through its window: open a chat, act on a bubble, type, Return.
public protocol WhatsAppDriver: AnyObject {
    var isBuilt: Bool { get }
    /// Sends text to the target's chat. With dryRun it opens the chat and checks it and its
    /// empty composer, then stops before typing anything.
    func sendText(_ target: WhatsAppTarget, text: String, dryRun: Bool) throws
    /// Sends a file (a photo, video or document) to the chat; with dryRun, stops before Send and discards it.
    func sendFile(_ target: WhatsAppTarget, path: String, dryRun: Bool) throws
    /// Adds the emoji as your reaction to the message (replacing the one you had), or takes yours back.
    func react(_ target: WhatsAppTarget, hint: WhatsAppHint, emoji: String, remove: Bool) throws
    /// Sends text quoting the message.
    func reply(_ target: WhatsAppTarget, hint: WhatsAppHint, text: String) throws
    /// Opens the chat, which WhatsApp marks read, and clears a by-hand unread mark.
    func markRead(_ target: WhatsAppTarget) throws
}

public final class NotBuiltWhatsApp: WhatsAppDriver {
    public init() {}
    public var isBuilt: Bool { false }
    func no() -> BanterError { BanterError("unavailable", "WhatsApp isn't built into this banterd", reason: "not_built") }
    public func sendText(_ target: WhatsAppTarget, text: String, dryRun: Bool) throws { throw no() }
    public func sendFile(_ target: WhatsAppTarget, path: String, dryRun: Bool) throws { throw no() }
    public func react(_ target: WhatsAppTarget, hint: WhatsAppHint, emoji: String, remove: Bool) throws { throw no() }
    public func reply(_ target: WhatsAppTarget, hint: WhatsAppHint, text: String) throws { throw no() }
    public func markRead(_ target: WhatsAppTarget) throws { throw no() }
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
    /// `hint` says what the message looks like in the transcript, for bubbles Messages scrolls to
    /// but doesn't select (photos and other attachments).
    func react(_ chat: ChatTarget, guid: String, part: Int, kind: String, emoji: String?, remove: Bool, hint: MessageHint?) throws
    func reply(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws
    func edit(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws
    func unsend(_ chat: ChatTarget, guid: String, part: Int, hint: MessageHint?) throws
    /// `latest`: the chat's newest message, whose link selects the conversation when the chat's
    /// own link doesn't.
    func markRead(_ chat: ChatTarget, latest: String?) throws
    func setTyping(_ chat: ChatTarget, on: Bool) throws
    /// Whether the chat open in Messages shows the other side typing; nil if unknown.
    func typingStatus() -> (chat: String?, active: Bool)?
    /// Starts a conversation Messages doesn't have yet: a New Message to these handles with this
    /// text. With dryRun it stops just before Send and discards the draft.
    func compose(to handles: [String], text: String, allowSMS: Bool, dryRun: Bool) throws -> ComposeOutcome
    /// Has Messages download an attachment it hasn't yet: part `part` of message `guid`, a file
    /// Messages names `name`.
    func download(_ chat: ChatTarget, guid: String, part: Int, name: String?, hint: MessageHint?) throws
}

public extension RichActions {
    func react(_ chat: ChatTarget, guid: String, part: Int, kind: String, emoji: String?, remove: Bool) throws {
        try react(chat, guid: guid, part: part, kind: kind, emoji: emoji, remove: remove, hint: nil)
    }
    func reply(_ chat: ChatTarget, guid: String, part: Int, text: String) throws { try reply(chat, guid: guid, part: part, text: text, hint: nil) }
    func edit(_ chat: ChatTarget, guid: String, part: Int, text: String) throws { try edit(chat, guid: guid, part: part, text: text, hint: nil) }
    func unsend(_ chat: ChatTarget, guid: String, part: Int) throws { try unsend(chat, guid: guid, part: part, hint: nil) }
    func markRead(_ chat: ChatTarget) throws { try markRead(chat, latest: nil) }
    func download(_ chat: ChatTarget, guid: String, part: Int, name: String?) throws {
        try download(chat, guid: guid, part: part, name: name, hint: nil)
    }
}

/// What serve knows of a message part from chat.db, so the agent can find its bubble when
/// Messages' link scrolls to it without selecting it (on macOS 26.7 it selects text bubbles only).
/// Never logged: the name is matched against bubble labels in memory.
public struct MessageHint: Equatable {
    public var date: Date?
    public var fromMe: Bool?
    /// The part is a photo, video or other file rather than text.
    public var attachment: Bool
    /// The attachment's file name, as Messages shows it until the file is downloaded.
    public var name: String?
    /// Which of the `count` parts of this kind, on this side of the chat, sent in the same local
    /// minute (the transcript shows only the minute), this one is, oldest first.
    public var ordinal: Int?
    public var count: Int?

    public init(date: Date? = nil, fromMe: Bool? = nil, attachment: Bool = false, name: String? = nil, ordinal: Int? = nil, count: Int? = nil) {
        self.date = date; self.fromMe = fromMe; self.attachment = attachment; self.name = name; self.ordinal = ordinal; self.count = count
    }

    public var json: JSON {
        var o: [(String, JSON)] = [("attachment", .bool(attachment))]
        if let date { o.append(("date", .double(date.timeIntervalSince1970))) }
        if let fromMe { o.append(("from_me", .bool(fromMe))) }
        if let name { o.append(("name", .string(name))) }
        if let ordinal, let count { o.append(("ordinal", .int(Int64(ordinal)))); o.append(("count", .int(Int64(count)))) }
        return .object(o)
    }

    public init?(json: JSON?) {
        guard let j = json, j.object != nil else { return nil }
        date = j["date"]?.double.map { Date(timeIntervalSince1970: $0) }
        fromMe = j["from_me"]?.bool
        attachment = j["attachment"]?.bool ?? false
        name = j["name"]?.string
        ordinal = j["ordinal"]?.int.map(Int.init)
        count = j["count"]?.int.map(Int.init)
    }
}

/// What the New Message showed: the service Messages would send on, and how many recipients the
/// To field took.
public struct ComposeOutcome: Equatable {
    public var service: String
    public var recipients: Int
    public var sent: Bool
    public var json: JSON {
        .object([("service", .string(service)), ("recipients", .int(Int64(recipients))), ("sent", .bool(sent))])
    }
}

public final class NotBuiltRichActions: RichActions {
    public init() {}
    public var isBuilt: Bool { false }
    func no() -> BanterError { BanterError("unavailable", "rich actions aren't built into this banterd", reason: "not_built") }
    public func react(_ chat: ChatTarget, guid: String, part: Int, kind: String, emoji: String?, remove: Bool, hint: MessageHint?) throws { throw no() }
    public func reply(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws { throw no() }
    public func edit(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws { throw no() }
    public func unsend(_ chat: ChatTarget, guid: String, part: Int, hint: MessageHint?) throws { throw no() }
    public func markRead(_ chat: ChatTarget, latest: String?) throws { throw no() }
    public func setTyping(_ chat: ChatTarget, on: Bool) throws { throw no() }
    public func typingStatus() -> (chat: String?, active: Bool)? { nil }
    public func compose(to handles: [String], text: String, allowSMS: Bool, dryRun: Bool) throws -> ComposeOutcome { throw no() }
    public func download(_ chat: ChatTarget, guid: String, part: Int, name: String?, hint: MessageHint?) throws { throw no() }
}

// MARK: - The Accessibility route, against an abstract Messages UI

/// Deep links Messages opens without stealing focus (as Beeper's platform-imessage does).
public enum MessagesLink: Equatable {
    case message(guid: String, part: Int)
    case chat(ChatTarget)
    /// A New Message with these recipients in its To field. Messages opens the existing
    /// conversation instead when the addresses already have one.
    case compose([String])

    public var url: String {
        if case .compose(let handles) = self {
            // Percent-encoded by hand: a literal + would come through as a space.
            return "imessage://open?addresses=" + handles.map(Self.encoded).joined(separator: ",")
        }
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
                // By hand, as for compose: a literal + comes through as a space, and Messages then
                // starts a New Message to that number instead of showing the conversation.
                return "imessage:open?address=" + Self.encoded(t.handles.first ?? t.identifier)
            }
        case .compose:
            break
        }
        return c.url?.absoluteString ?? "imessage://open"
    }

    static func encoded(_ handle: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "@._-")
        return handle.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
}

/// A bubble in the transcript's view: its label, how far its middle sits below the middle of the
/// transcript (negative: above), and whether it's on the trailing side (sent).
public struct BubbleInView<Element> {
    public var element: Element
    public var label: String
    public var offset: Double
    public var trailing: Bool
    public init(element: Element, label: String, offset: Double, trailing: Bool) {
        self.element = element; self.label = label; self.offset = offset; self.trailing = trailing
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
    /// A context-menu item by title (a trailing ellipsis ignored), once the open menu shows it.
    func menuItem(titled titles: [String], timeout: TimeInterval) throws -> Element
    /// Whether the reply view (the thread's own transcript, whose composer sends into the
    /// thread) is open.
    func replyViewIsOpen() -> Bool
    /// The tapback picker's button for a reaction id (heart, thumbsUp, … or an emoji).
    func tapbackButton(id: String, timeout: TimeInterval) throws -> Element
    func isSelected(_ el: Element) -> Bool
    func press(_ el: Element) throws
    func bodyField(timeout: TimeInterval) throws -> Element
    func focusedTextField(timeout: TimeInterval) throws -> Element
    func value(_ el: Element) -> String
    /// A text field's placeholder (what it shows while empty).
    func placeholder(_ el: Element) -> String
    func setValue(_ el: Element, _ s: String) throws
    func pressReturn(in el: Element) throws
    /// The selected conversation's actions. Messages' list has only the rows on screen; for a
    /// selected row scrolled out of view Accessibility answers a stand-in with no actions, so the
    /// list is paged until the row is in view.
    func selectedConversationActions() throws -> [String]
    func performOnSelectedConversation(action: String) throws
    /// Scrolls the conversation list back to where it was before `selectedConversationActions`.
    func restoreConversationList()
    func cancelOverlays()
    func transcriptShowsTyping() -> Bool?
    func selectedChatTitle() -> String?
    /// Whether Messages is the app in front on the Mac: someone is using it there.
    func isFrontmost() -> Bool
    func sleep(_ seconds: TimeInterval)
    /// Whether the conversation list has a New Message (a compose that isn't a chat yet).
    func newMessageIsOpen() -> Bool
    /// The To field's recipients, as Messages describes each: "Maya Okafor, maya@example.com",
    /// "+1 (415) 555-0142, +14155550142", or "nobody@example.com, Not registered".
    func composeRecipients() -> [String]
    /// Deletes the New Message, draft and all, with its row's own trash action.
    func discardNewMessage() throws
    /// What Accessibility says a bubble is: "Maya, Image attached, IMG_0001.HEIC, Image, 4:51 PM"
    /// for a photo the Mac doesn't have yet. Read to match a file name, never logged.
    func label(_ el: Element) -> String
    /// The transcript's bubbles whose label names this file. Once a photo is downloaded its
    /// bubble shows the picture ("Includes picture") instead of the name.
    func transcriptBubbles(naming name: String) -> [Element]
    /// The button that dismisses an open alert showing one of these titles, if one is open.
    func alertButton(showing titles: [String]) -> Element?
    /// The transcript's bubbles in view, top to bottom.
    func bubblesInView() -> [BubbleInView<Element>]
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
    public var newMessage = "New Message"
    /// The alert Messages shows when a click on an attachment can't download it.
    public var downloadFailed = ["Unable to download Item", "Unable to download Image", "Unable to download Video"]
    /// What a bubble's label says for a photo, video or other file: "Maya, Includes picture, 4:51 PM",
    /// or "Maya, Image attached, IMG_0001.HEIC, Image, 4:51 PM" before it's downloaded.
    public var attachmentLabels = ["Includes picture", "Includes video", "Image", "Video", "Photo", "Live Photo", "Audio message", "Sticker"]
    /// "%@ attached", after the %@.
    public var attachedSuffix = " attached"
    /// The small copy of the original Messages shows above each reply: "Maya, Reply Preview,
    /// Includes picture, 4:51 PM". Never the message itself.
    public var replyPreview = "Reply Preview"
    public var to = "To:"
    /// The composer's placeholder names the service a New Message would go out on.
    public var servicePlaceholders: [String: String] = [
        "iMessage": "iMessage", "Text Message • SMS": "SMS", "Text Message": "SMS", "Text Message • RCS": "RCS",
    ]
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
    /// How Messages labels a bubble's time: the Mac's short time style ("4:51 PM", "16:51").
    let timeLabel: (Date) -> String

    public init(ui: UI, strings: MessagesStrings = MessagesStrings(), timeLabel: ((Date) -> String)? = nil) {
        self.ui = ui
        self.strings = strings
        self.timeLabel = timeLabel ?? { date in
            let f = DateFormatter()
            f.locale = .autoupdatingCurrent
            f.timeZone = .autoupdatingCurrent
            f.dateStyle = .none
            f.timeStyle = .short
            return f.string(from: date)
        }
    }

    public var isBuilt: Bool { true }

    static var tapbackIDs: [String: String] { TapbackIDs.map }
}

/// Accessibility action and menu titles, compared the way Messages varies them.
public enum ActionTitle {
    /// An action's title: "Name:Reply…\nTarget:0x0\nSelector:(null)" is "Reply…".
    public static func of(_ raw: String) -> String {
        guard raw.hasPrefix("Name:") else { return raw }
        return String(raw.dropFirst(5).prefix { $0 != "\n" })
    }

    /// A title without a trailing ellipsis: Messages on macOS 26.7 calls the action "Reply…"
    /// where ChatKit's string (and earlier releases) say "Reply".
    public static func bare(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("…") { t.removeLast() } else if t.hasSuffix("...") { t.removeLast(3) }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// The first of `names` whose title is one of `titles`, ignoring a trailing ellipsis.
    public static func match(_ names: [String], _ titles: [String]) -> String? {
        for t in titles {
            let want = bare(t)
            if let n = names.first(where: { bare(of($0)) == want }) { return n }
        }
        return nil
    }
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

    /// An internal error at a named step, shaped like the ones `step` makes.
    func fail(at what: String, _ m: String) -> BanterError { BanterError("internal", "\(what): Messages UI: \(m)") }

    /// Runs one Accessibility step and names it in any internal error, so a failure says which
    /// step broke ("reply: perform Reply…: Messages UI: …") in error.message and the agent log.
    /// Never put message text in a step's name.
    /// Failures before anything can have reached the other person (the chat didn't open, the
    /// bubble wasn't found, the reply view never opened) say so with reason `not_sent`, so a
    /// retry with the same client_id runs again instead of getting this failure back.
    func beforeSending<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch var e as BanterError where e.kind == "internal" {
            if e.reason == nil { e.reason = "not_sent" }
            throw e
        }
    }

    func step<T>(_ what: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch var e as BanterError where e.kind == "internal" {
            e.message = "\(what): \(e.message)"
            throw e
        }
    }

    static func title(ofAction raw: String) -> String { ActionTitle.of(raw) }
    static func match(_ names: [String], _ titles: [String]) -> String? { ActionTitle.match(names, titles) }

    func action(_ el: UI.Element, titled titles: [String]) -> String? {
        Self.match(ui.actionNames(el), titles)
    }

    /// The titles an element offers, for error messages (UI strings only, never message text).
    func offered(_ el: UI.Element) -> String {
        let t = ui.actionNames(el).map { Self.title(ofAction: $0) }.filter { !$0.hasPrefix("AX") }
        return t.isEmpty ? "none" : t.prefix(24).joined(separator: ", ")
    }

    /// Opens the chat. Answers false, having deleted it, when Messages started a New Message
    /// instead of showing the conversation (it does for an address it doesn't match to one).
    @discardableResult
    func openChat(_ chat: ChatTarget) throws -> Bool {
        let composing = ui.newMessageIsOpen()
        try ui.open(.chat(chat))
        ui.sleep(0.3)
        if !composing, ui.newMessageIsOpen() {
            discardCompose()
            lastOpened = nil
            return false
        }
        lastOpened = (chat.guid, ui.selectedChatTitle())
        return true
    }

    /// Opens the chat and returns the message's bubble, keeping the chat's draft as it was.
    func withMessage<T>(_ chat: ChatTarget, guid: String, part: Int, hint: MessageHint?, _ body: (UI.Element) throws -> T) throws -> T {
        // A New Message in place of the chat is deleted; the message link below shows the chat.
        let shown = try beforeSending { try step("open the chat") { try openChat(chat) } }
        let field = shown ? try? ui.bodyField(timeout: 1.5) : nil
        let draft = field.map { ui.value($0) }
        let cell = try beforeSending {
            try step("open the message link") { try ui.open(.message(guid: guid, part: part)) }
            return try step("find the selected bubble") { try linkedBubble(hint) }
        }
        let result = try body(cell)
        if let draft, let f = try? ui.bodyField(timeout: 1), ui.value(f) != draft {
            try? ui.setValue(f, draft)
        }
        return result
    }

    static func normalized(_ s: String) -> String {
        var t = s
        for c in ["\u{200E}", "\u{200F}", "\u{202A}", "\u{202C}"] { t = t.replacingOccurrences(of: c, with: "") }
        for c in ["\u{202F}", "\u{00A0}"] { t = t.replacingOccurrences(of: c, with: " ") }
        return t.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// A bubble label's comma-separated pieces: "Maya, Includes picture, 4:51 PM".
    static func pieces(_ label: String) -> [String] { label.components(separatedBy: ", ").map(normalized) }

    func isAttachment(_ label: String, name: String?) -> Bool {
        if let name, !name.isEmpty, label.contains(name) { return true }
        let marks = Set(strings.attachmentLabels.map(Self.normalized))
        let suffix = Self.normalized(strings.attachedSuffix)
        return Self.pieces(label).contains { marks.contains($0) || (!suffix.isEmpty && $0.hasSuffix(" " + suffix)) }
    }

    /// Whether a bubble's label agrees with what serve knows: the time it shows, and for an
    /// attachment that it shows one.
    func fits(_ label: String, _ hint: MessageHint) -> Bool {
        let pieces = Self.pieces(label)
        if pieces.contains(Self.normalized(strings.replyPreview)) { return false }
        if let date = hint.date, !pieces.contains(Self.normalized(timeLabel(date))) { return false }
        return !hint.attachment || isAttachment(label, name: hint.name)
    }

    enum Pick { case one(UI.Element), many(Int), none }

    /// The bubble a message link scrolled to but didn't select. Messages puts the linked message in
    /// the middle of the transcript (unless the chat can't scroll that far), so among the bubbles
    /// on its side that show its time and kind: the only one; else the `ordinal`th when all the
    /// minute's are in view; else the one in the middle, if it clearly is.
    func pickInView(_ hint: MessageHint) -> Pick {
        var c = ui.bubblesInView().filter { fits($0.label, hint) }
        if let fromMe = hint.fromMe { c = c.filter { $0.trailing == fromMe } }
        if c.isEmpty { return .none }
        if c.count == 1 { return .one(c[0].element) }
        if let n = hint.count, let i = hint.ordinal, c.count == n, i >= 0, i < n { return .one(c[i].element) }
        let byDistance = c.sorted { abs($0.offset) < abs($1.offset) }
        let near = abs(byDistance[0].offset), next = abs(byDistance[1].offset)
        if near <= 60, next - near >= 40 { return .one(byDistance[0].element) }
        return .many(c.count)
    }

    /// After a message link: the bubble Messages selected (it does for text), or for a part it
    /// doesn't select (a photo, a file), the one `hint` points to.
    func linkedBubble(_ hint: MessageHint?) throws -> UI.Element {
        // A text bubble selected by an earlier link stays selected for a couple of seconds: for an
        // attachment, only take a selection that shows one.
        let wait: TimeInterval = hint?.attachment == true ? 0.6 : 2
        if let cell = try? ui.selectedMessageCell(timeout: wait), hint.map({ !$0.attachment || isAttachment(ui.label(cell), name: $0.name) }) ?? true {
            return cell
        }
        guard let hint else { return try ui.selectedMessageCell(timeout: 0) }
        var last = Pick.none
        for _ in 0..<8 {
            last = pickInView(hint)
            if case .one(let el) = last { return el }
            ui.sleep(0.2)
        }
        if case .many(let n) = last {
            throw fail(at: "find the linked bubble", "Messages selected no bubble, and \(n) in view look like the message")
        }
        throw fail(at: "find the linked bubble", "Messages selected no bubble, and none in view looks like the message")
    }

    public func react(_ chat: ChatTarget, guid: String, part: Int, kind: String, emoji: String?, remove: Bool, hint: MessageHint?) throws {
        guard Reactions.kinds.contains(kind), kind != "sticker" else {
            throw BanterError("bad_request", "can't send a \(kind) reaction")
        }
        try serialized {
            try withMessage(chat, guid: guid, part: part, hint: hint) { cell in
                if kind != "emoji", !remove, let title = strings.directTapback[kind], let a = action(cell, titled: [title]) {
                    try step("perform \(Self.title(ofAction: a))") { try ui.perform(cell, action: a) }
                    return
                }
                if kind == "emoji" {
                    guard let emoji, !emoji.isEmpty else { throw BanterError("bad_request", "emoji reaction needs emoji") }
                    if !remove { throw BanterError("unavailable", "adding a custom emoji tapback isn't built yet", reason: "not_built") }
                }
                guard let a = action(cell, titled: strings.react) else {
                    throw fail(at: "find the React action", "the bubble offers no \(strings.react.joined(separator: " or ")) action (it offers: \(offered(cell)))")
                }
                try step("perform \(Self.title(ofAction: a))") { try ui.perform(cell, action: a) }
                ui.sleep(0.75) // the picker animates in
                let id = kind == "emoji" ? (emoji ?? "") : (Self.tapbackIDs[kind] ?? kind)
                let button = try step("find the tapback picker's \(id) button") { try ui.tapbackButton(id: id, timeout: 1.5) }
                let want = !remove
                if ui.isSelected(button) != want {
                    try step("press the \(id) tapback") { try ui.press(button) }
                    ui.sleep(0.2)
                    guard ui.isSelected(button) == want else { throw fail(at: "press the \(id) tapback", "the tapback didn't change") }
                }
            }
        }
    }

    public func reply(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws {
        guard !text.isEmpty else { throw BanterError.bad("empty reply") }
        try serialized {
            try withMessage(chat, guid: guid, part: part, hint: hint) { cell in
                // The bubble's own Reply action opened the reply view before macOS 26.7; there,
                // performed in the background, it does nothing, and the bubble's context menu
                // item "Reply…" opens it. Try the action, then the menu.
                let field = try beforeSending { () -> UI.Element in
                    var opened = false
                    if let a = action(cell, titled: [strings.reply]) {
                        try step("perform \(Self.title(ofAction: a))") { try ui.perform(cell, action: a) }
                        opened = waitForReplyView(1)
                    }
                    if !opened {
                        try step("show the bubble's menu") { try ui.showMenu(cell) }
                        let item: UI.Element
                        do {
                            item = try step("find the menu's \(strings.reply) item") { try ui.menuItem(titled: [strings.reply], timeout: 1) }
                        } catch let e as BanterError where e.kind == "internal" {
                            var e = e
                            e.message += " (the bubble offers: \(offered(cell)))"
                            throw e
                        }
                        try step("press the menu's \(strings.reply) item") { try ui.press(item) }
                        opened = waitForReplyView(1.5)
                    }
                    // Never type unless the reply view is open: the focused field would be the chat's
                    // own composer, and the text would go out as a plain message.
                    guard opened else { throw fail(at: "open the reply view", "neither the bubble's \(strings.reply) action nor its menu opened it") }
                    let field = try step("find the reply field") { try ui.focusedTextField(timeout: 1.5) }
                    guard ui.replyViewIsOpen() else { throw fail(at: "find the reply field", "the reply view closed") }
                    return field
                }
                try step("set the reply text") { try ui.setValue(field, text) }
                try step("press Return in the reply field") { try ui.pressReturn(in: field) }
                // Close the reply view once Messages has taken the text, so the chat's draft is
                // put back into the chat's own composer, not the reply one.
                for _ in 0..<20 {
                    if ui.value(field).isEmpty { break }
                    ui.sleep(0.1)
                }
                ui.cancelOverlays()
                ui.sleep(0.2)
            }
        }
    }

    func waitForReplyView(_ timeout: TimeInterval) -> Bool {
        var waited: TimeInterval = 0
        while true {
            if ui.replyViewIsOpen() { return true }
            if waited >= timeout { return false }
            ui.sleep(0.1)
            waited += 0.1
        }
    }

    public func edit(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws {
        guard !text.isEmpty else { throw BanterError.bad("empty edit") }
        try serialized {
            try withMessage(chat, guid: guid, part: part, hint: hint) { cell in
                if let a = action(cell, titled: [strings.edit]) {
                    try step("perform \(Self.title(ofAction: a))") { try ui.perform(cell, action: a) }
                } else {
                    try step("show the bubble's menu") { try ui.showMenu(cell) }
                    let item = try step("find the menu's Edit item") { try ui.menuItem(identifier: "edit", timeout: 1) }
                    try step("press the menu's Edit item") { try ui.press(item) }
                }
                ui.sleep(0.4)
                let field = try step("find the edit field") { try ui.focusedTextField(timeout: 1.5) }
                try step("set the edited text") { try ui.setValue(field, text) }
                ui.sleep(0.25) // Messages ignores Return right after the edit field opens
                try step("press Return in the edit field") { try ui.pressReturn(in: field) }
            }
        }
    }

    public func unsend(_ chat: ChatTarget, guid: String, part: Int, hint: MessageHint?) throws {
        try serialized {
            try withMessage(chat, guid: guid, part: part, hint: hint) { cell in
                guard let a = action(cell, titled: [strings.undoSend]) else {
                    throw BanterError("refused", "Messages doesn't offer Undo Send for this message")
                }
                try step("perform \(Self.title(ofAction: a))") { try ui.perform(cell, action: a) }
            }
        }
    }

    public func markRead(_ chat: ChatTarget, latest: String?) throws {
        try serialized {
            if try !step("open the chat", { try openChat(chat) }) {
                // Messages started a New Message for the chat's address (deleted again): its newest
                // message's link shows the conversation instead.
                guard let latest else { throw fail(at: "open the chat", "Messages opened a New Message instead of the conversation") }
                try step("open the newest message's link") { try ui.open(.message(guid: latest, part: 0)) }
                ui.sleep(0.3)
                lastOpened = (chat.guid, ui.selectedChatTitle())
            }
            defer { ui.restoreConversationList() }
            // The row can be mid-update right after the open (no actions for a moment): look again.
            var actions: [String] = []
            for attempt in 0..<6 {
                actions = try step("find the selected conversation") { try ui.selectedConversationActions() }
                if Self.match(actions, [strings.markAsRead, strings.markAsUnread]) != nil || attempt == 5 { break }
                ui.sleep(0.25)
            }
            if let a = Self.match(actions, [strings.markAsRead]) {
                try step("perform \(Self.title(ofAction: a))") { try ui.performOnSelectedConversation(action: a) }
            } else if Self.match(actions, [strings.markAsUnread]) != nil {
                return // already read
            } else {
                let t = actions.map { Self.title(ofAction: $0) }.filter { !$0.hasPrefix("AX") }
                throw fail(at: "find Mark as Read", "the conversation offers no \(strings.markAsRead) action (it offers: \(t.isEmpty ? "none" : t.prefix(24).joined(separator: ", ")))")
            }
        }
    }

    /// Typing goes through the composer: a single space starts the indicator, clearing it stops.
    /// A draft already in the field is never touched. While Messages is in front on the Mac
    /// (someone is using it there), typing starts only in the chat it already shows: opening
    /// another would switch the conversation under them.
    public func setTyping(_ chat: ChatTarget, on: Bool) throws {
        try serialized {
            if on, ui.isFrontmost(), !(lastOpened?.guid == chat.guid && ui.selectedChatTitle() == lastOpened?.title) { return }
            guard try step("open the chat", { try openChat(chat) }) else {
                throw fail(at: "open the chat", "Messages opened a New Message instead of the conversation")
            }
            let field = try step("find the message field") { try ui.bodyField(timeout: 1.5) }
            let current = ui.value(field)
            if on {
                if current.isEmpty { try step("set the message field") { try ui.setValue(field, " ") } }
            } else if current == " " {
                try step("clear the message field") { try ui.setValue(field, "") }
            }
        }
    }

    /// A New Message, as Messages' own window starts one: the To field filled from an
    /// imessage://open?addresses= link, each recipient checked, the service read from the
    /// composer's placeholder, the text set, Return. Anything short of a send (a recipient Messages
    /// can't reach, SMS when it wasn't allowed, a dry run, a failed step) discards the draft, so
    /// nothing is left in Messages. A New Message someone was already writing on the Mac is never
    /// touched: the action is refused instead.
    public func compose(to handles: [String], text: String, allowSMS: Bool, dryRun: Bool) throws -> ComposeOutcome {
        guard !handles.isEmpty else { throw BanterError.bad("no recipients") }
        guard !text.isEmpty else { throw BanterError.bad("empty message") }
        return try serialized {
            if ui.newMessageIsOpen() {
                throw BanterError("refused", "Messages on the Mac already has a New Message open; send or delete it there first", reason: "draft_open")
            }
            try step("open a new message") { try ui.open(.compose(handles)) }
            var recipients: [String] = []
            var waited: TimeInterval = 0
            while true {
                if ui.newMessageIsOpen() {
                    recipients = ui.composeRecipients()
                    if recipients.count >= handles.count { break }
                }
                if waited >= 4 { break }
                ui.sleep(0.1)
                waited += 0.1
            }
            guard ui.newMessageIsOpen() else {
                // serve only asks when chat.db has no such chat, so Messages showing an existing
                // conversation means the two disagree; never type into it.
                throw fail(at: "open a new message", "Messages didn't open a New Message for these recipients")
            }
            do {
                guard recipients.count == handles.count else {
                    throw fail(at: "fill the To field", "it shows \(recipients.count) of \(handles.count) recipients")
                }
                let unreachable = handles.indices.filter { i in !recipients.contains { ComposeRecipient.matches($0, handles[i]) } }
                if !unreachable.isEmpty {
                    throw BanterError("refused", "Messages can't reach \(unreachable.count) of the recipients by iMessage or text message",
                                      reason: "not_registered", extra: [("unreachable", .array(unreachable.map { .int(Int64($0)) }))])
                }
                let field = try step("find the message field") { try ui.bodyField(timeout: 1.5) }
                let shown = ui.placeholder(field)
                let placeholder = shown.isEmpty ? ui.value(field) : shown
                guard let service = strings.servicePlaceholders[placeholder] else {
                    throw fail(at: "read the service", "the message field shows neither iMessage nor Text Message")
                }
                if service != "iMessage" && !allowSMS {
                    throw BanterError("refused", "not everyone here has iMessage; Messages would send this as a text message (\(service))",
                                      reason: "not_imessage", extra: [("sms_available", .bool(true)), ("service", .string(service))])
                }
                try step("set the message text") { try ui.setValue(field, text) }
                guard ui.value(field) == text else { throw fail(at: "set the message text", "the field didn't take the text") }
                if dryRun {
                    discardCompose()
                    return ComposeOutcome(service: service, recipients: recipients.count, sent: false)
                }
                try step("press Return in the message field") { try ui.pressReturn(in: field) }
                for _ in 0..<30 {
                    let v = ui.value(field)
                    if v.isEmpty || v != text { break }
                    ui.sleep(0.1)
                }
                return ComposeOutcome(service: service, recipients: recipients.count, sent: true)
            } catch {
                discardCompose()
                throw error
            }
        }
    }

    /// How long to watch for Messages' "Unable to download" alert after the click.
    static var downloadAlertWait: TimeInterval { 10 }

    /// Messages downloads an attachment it doesn't have (one Messages in iCloud never fetched, or a
    /// transfer that never started) only when its bubble is clicked, its own "Click to Download":
    /// opening the chat with the bubble in view doesn't start it, and no menu offers it. So: open
    /// the message, find the bubble that still names the file, press it, and watch for the alert
    /// Messages shows when it can't, which is dismissed and reported. serve confirms the file in
    /// chat.db. The chat's draft is kept, as for every action.
    public func download(_ chat: ChatTarget, guid: String, part: Int, name: String?, hint: MessageHint?) throws {
        let name = name?.trimmingCharacters(in: .whitespaces) ?? ""
        try serialized {
            try step("open the chat") { try openChat(chat) }
            let field = try? ui.bodyField(timeout: 1.5)
            let draft = field.map { ui.value($0) }
            defer {
                if let draft, let f = try? ui.bodyField(timeout: 1), ui.value(f) != draft { try? ui.setValue(f, draft) }
            }
            try step("open the message link") { try ui.open(.message(guid: guid, part: part)) }
            // The bubble that names the file: the selected one when the link selected it, else any
            // in view (a message with several photos shows one bubble each).
            var bubble: UI.Element?
            var waited: TimeInterval = 0
            while bubble == nil {
                if let cell = try? ui.selectedMessageCell(timeout: 0), name.isEmpty || ui.label(cell).contains(name) {
                    bubble = cell
                } else if !name.isEmpty {
                    bubble = ui.transcriptBubbles(naming: name).first
                }
                if bubble == nil, let hint, case .one(let el) = pickInView(hint) { bubble = el }
                if bubble != nil || waited >= 2 { break }
                ui.sleep(0.1)
                waited += 0.1
            }
            guard let bubble else {
                throw fail(at: "find the attachment's bubble", "no bubble in view names the file")
            }
            try step("press the attachment") { try ui.press(bubble) }
            waited = 0
            while waited < Self.downloadAlertWait {
                ui.sleep(0.25)
                waited += 0.25
                if let ok = ui.alertButton(showing: strings.downloadFailed) {
                    try? ui.press(ok)
                    throw BanterError("unconfirmed", "Messages couldn't download it (it showed \"\(strings.downloadFailed[0])\")",
                                      reason: "download_failed")
                }
                // Downloading: the bubble stops naming the file once the picture is in.
                if !name.isEmpty, ui.transcriptBubbles(naming: name).isEmpty { return }
            }
        }
    }

    func discardCompose() {
        if let f = try? ui.bodyField(timeout: 0.5) { try? ui.setValue(f, "") }
        try? ui.discardNewMessage()
        ui.sleep(0.2)
    }

    public func typingStatus() -> (chat: String?, active: Bool)? {
        queue.sync { () -> (chat: String?, active: Bool)? in
            guard let opened = lastOpened, let t = ui.transcriptShowsTyping() else { return nil }
            guard ui.selectedChatTitle() == opened.title else { return (nil, false) }
            return (opened.guid, t)
        }
    }
}

/// One To-field recipient as Messages describes it: "<shown name>, <handle>", or
/// "<address>, Not registered" for one it can't reach.
public enum ComposeRecipient {
    public static func matches(_ description: String, _ handle: String) -> Bool {
        let d = description.replacingOccurrences(of: "\u{200E}", with: "").replacingOccurrences(of: "\u{200F}", with: "")
        guard let comma = d.range(of: ", ", options: .backwards) else { return Handles.key(d) == Handles.key(handle) }
        let detail = String(d[comma.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard detail.contains("@") || Handles.digits(detail).count >= 3 else { return false }
        return Handles.key(detail) == Handles.key(handle)
    }
}
