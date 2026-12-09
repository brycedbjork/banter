import XCTest
@testable import BanterCore

/// A Messages window in memory: bubbles with actions, a tapback picker, a composer.
final class FakeUI: MessagesUI {
    final class El {
        var name: String
        var actions: [String] = []
        var selected = false
        var value = ""
        var label = ""
        init(_ n: String) { name = n }
    }
    typealias Element = El

    var log: [String] = []
    var cells: [String: El] = [:]      // "p:part/guid" → bubble
    var current: El?
    var openChat: String?
    var drafts: [String: El] = [:]     // chat → composer
    var replyField = El("reply")
    var tapbacks: [String: El] = [:]
    var typing = false
    var convActions = ["Name:Mark as Read\nTarget:0x0"]
    // The New Message: its To field and composer, whose placeholder names the service.
    var composeOpen = false
    var composeTo: [String] = []
    var composeField = El("compose")
    var composePlaceholder = "iMessage"
    var unreachable: Set<String> = []
    var composeTakesRecipients = true

    func bubble(_ guid: String, part: Int = 0, actions: [String]) -> El {
        let e = El("bubble \(guid)")
        e.actions = actions
        cells["p:\(part)/\(guid)"] = e
        return e
    }

    func open(_ link: MessagesLink) throws {
        log.append("open \(link.url)")
        switch link {
        case .message(let guid, let part):
            current = cells["p:\(part)/\(guid)"]
            if let c = linkedChats[guid] { openChat = c }
        case .chat(let t):
            // Messages matching no conversation to the address starts a New Message instead.
            if chatOpensNewMessage { composeOpen = true; composeField.value = ""; return }
            openChat = t.guid; if drafts[t.guid] == nil { drafts[t.guid] = El("composer") }
        case .compose(let handles):
            composeOpen = true
            composeTo = composeTakesRecipients ? handles.map { unreachable.contains($0) ? "\($0), Not registered" : "Someone, \($0)" } : []
            composeField.value = ""
        }
    }
    func selectedMessageCell(timeout: TimeInterval) throws -> El {
        guard let c = current else { throw BanterError("internal", "no bubble") }
        return c
    }
    func actionNames(_ el: El) -> [String] { el.actions }
    func perform(_ el: El, action: String) throws {
        log.append("perform \(action.split(separator: "\n").first ?? "")")
        if action.hasPrefix("Name:Reply") {
            if replyActionWorks { replyOpen = true; replyField.value = ""; focused = replyField }
        } else if focusAfterPerform, action.hasPrefix("Name:Edit") { replyField.value = "" ; focused = replyField }
    }
    var focusAfterPerform = true
    /// macOS 26.7: the bubble's Reply… action does nothing in the background; its menu item works.
    var replyActionWorks = true
    var menuOffersReply = true
    var replyOpen = false
    func menuItem(titled titles: [String], timeout: TimeInterval) throws -> El {
        guard menuOffersReply, titles.map(ActionTitle.bare).contains("Reply") else { throw BanterError("internal", "Messages UI: menu item \(titles[0]) not found") }
        return El("menu Reply…")
    }
    func replyViewIsOpen() -> Bool { replyOpen }
    var focused: El?
    func showMenu(_ el: El) throws { log.append("menu") }
    func menuItem(identifier: String, timeout: TimeInterval) throws -> El {
        guard identifier == "edit" else { throw BanterError("internal", "no item") }
        return El("menu edit")
    }
    func tapbackButton(id: String, timeout: TimeInterval) throws -> El {
        if let b = tapbacks[id] { return b }
        let b = El(id); tapbacks[id] = b; return b
    }
    func isSelected(_ el: El) -> Bool { el.selected }
    func press(_ el: El) throws {
        log.append("press \(el.name)")
        if tapbacks.values.contains(where: { $0 === el }) { el.selected.toggle() }
        if el.name == "menu edit" { focused = replyField }
        if el.name == "menu Reply…" { replyOpen = true; replyField.value = ""; focused = replyField }
        if el.label.contains(" attached, ") {
            // Messages' click to download: the picture comes in, or the alert says it can't.
            if downloadFails { alertOpen = true } else { el.label = "Someone, Includes picture, 4:51 PM" }
        }
        if el.name == "alert OK" { alertOpen = false }
    }
    var downloadFails = false
    var alertOpen = false
    func label(_ el: El) -> String { el.label }
    func transcriptBubbles(naming name: String) -> [El] {
        cells.values.filter { $0.label.contains(name) }.sorted { $0.name < $1.name }
    }
    func alertButton(showing titles: [String]) -> El? {
        alertOpen && titles.contains("Unable to download Item") ? El("alert OK") : nil
    }
    func bodyField(timeout: TimeInterval) throws -> El {
        if composeOpen { return composeField }
        guard let c = openChat, let d = drafts[c] else { throw BanterError("internal", "no composer") }
        return d
    }
    func focusedTextField(timeout: TimeInterval) throws -> El {
        guard let f = focused else { throw BanterError("internal", "nothing focused") }
        return f
    }
    func value(_ el: El) -> String { el.value }
    func placeholder(_ el: El) -> String { el === composeField ? composePlaceholder : "" }
    func setValue(_ el: El, _ s: String) throws { log.append("set \(el.name)=\(s)"); el.value = s }
    func pressReturn(in el: El) throws { log.append("return \(el.name)"); if el === replyField || el === composeField { el.value = "" } }
    func selectedConversationActions() throws -> [String] { convSequence.isEmpty ? convActions : convSequence.removeFirst() }
    /// Answers before `convActions`, one per look: the row Messages is still updating.
    var convSequence: [[String]] = []
    func restoreConversationList() { log.append("restore list") }
    var chatOpensNewMessage = false
    var linkedChats: [String: String] = [:]   // message guid → chat its link shows
    var inView: [BubbleInView<El>] = []
    func bubblesInView() -> [BubbleInView<El>] { inView }
    func performOnSelectedConversation(action: String) throws { log.append("conv \(action.split(separator: "\n").first ?? "")") }
    func cancelOverlays() { if replyOpen { log.append("cancel reply view") }; replyOpen = false }
    func transcriptShowsTyping() -> Bool? { typing }
    func selectedChatTitle() -> String? { openChat }
    var frontmost = false
    func isFrontmost() -> Bool { frontmost }
    func sleep(_ seconds: TimeInterval) {}
    func newMessageIsOpen() -> Bool { composeOpen }
    func composeRecipients() -> [String] { composeOpen ? composeTo : [] }
    func discardNewMessage() throws { log.append("discard"); composeOpen = false }
}

final class ActionTests: XCTestCase {
    let chat = ChatTarget(guid: "any;-;+14155550101", identifier: "+14155550101", isGroup: false, service: "iMessage", handles: ["+14155550101"])
    let group = ChatTarget(guid: "any;+;chat9", identifier: "chat9", isGroup: true, service: "iMessage", handles: ["+14155550101", "+14155550103"])

    func testCapabilitiesAreHonest() {
        let ok = SessionState(onConsole: true, screenLocked: false, messagesRunning: true, accessibilityTrusted: true, automation: .granted)
        let all = Capability.compute(ok, richBuilt: true)
        XCTAssertEqual(all.filter { Capability.messagesMethods.contains($0.key) }, Dictionary(uniqueKeysWithValues: Capability.messagesMethods.map { ($0, "ok") }))
        XCTAssertEqual(all["whatsapp.send.text"], "not_built", "an agent without the WhatsApp driver says so")
        XCTAssertEqual(Capability.compute(ok, richBuilt: false)["react"], "not_built")
        XCTAssertEqual(Capability.compute(ok, richBuilt: false)["send.text"], "ok")
        var s = ok; s.screenLocked = true
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["react"], "locked")
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["send.text"], "unknown") // Q6: untested while locked
        s = ok; s.onConsole = false
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["typing.set"], "locked")
        s = ok; s.accessibilityTrusted = false
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["edit"], "no_grant")
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["send.file"], "ok")
        s.screenLocked = true // locked and no grant: unlocking alone wouldn't help
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["react"], "no_grant")
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["send.text"], "unknown")
        s = ok; s.automation = .notDetermined
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["send.text"], "no_grant")
        s = ok; s.messagesRunning = false; s.automation = .messagesNotRunning
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["send.text"], "messages_down")
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["unsend"], "messages_down")
    }

    // A fixed clock face for bubble labels, as Messages would show these times.
    static func at(_ hhmm: String) -> Date {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: "2026-12-01 " + hhmm)!
    }
    func actions(_ ui: FakeUI) -> UIRichActions<FakeUI> {
        UIRichActions(ui: ui, timeLabel: { d in
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "h:mm\u{202F}a"
            return f.string(from: d)
        })
    }
    func inView(_ ui: FakeUI, _ items: [(String, String, Double, Bool)]) -> [FakeUI.El] {
        let els = items.map { item -> FakeUI.El in
            let e = FakeUI.El(item.0); e.label = item.1; e.actions = ["AXShowMenu", "Name:Heart\nTarget:0x0", "Name:Reply…\nTarget:0x0"]; return e
        }
        ui.inView = zip(els, items).map { BubbleInView(element: $0, label: $1.1, offset: $1.2, trailing: $1.3) }
        return els
    }

    func testOneToOneLinksEncodeThePlus() {
        // A literal + reaches Messages as a space, and it starts a New Message instead.
        XCTAssertEqual(MessagesLink.chat(chat).url, "imessage:open?address=%2B14155550101")
        let mail = ChatTarget(guid: "any;-;ada@example.com", identifier: "ada@example.com", isGroup: false, service: "iMessage", handles: [])
        XCTAssertEqual(MessagesLink.chat(mail).url, "imessage:open?address=ada@example.com")
    }

    func testReplyToAPhotoMessagesScrolledToButDidNotSelect() throws {
        // macOS 26.7: a message link selects text bubbles only; a photo is scrolled to the middle.
        let ui = FakeUI()
        let els = inView(ui, [("text before", "Someone, see you at six, 4:50 PM", -300, false),
                              ("photo", "Someone, Includes picture, 4:51 PM", 12, false),
                              ("caption", "Someone, look at this, 4:51 PM", 110, false),
                              ("mine", "Bryce, Includes picture, 4:51 PM", 220, true),
                              // The copy of the photo Messages shows above a reply to it.
                              ("preview", "Someone, Reply Preview, Includes picture, 4:51 PM", 330, false)])
        _ = els
        let a = actions(ui)
        let hint = MessageHint(date: Self.at("16:51"), fromMe: false, attachment: true, name: "IMG_0001.PNG", ordinal: 0, count: 1)
        try a.reply(chat, guid: "P1", part: 0, text: "nice", hint: hint)
        XCTAssertTrue(ui.log.contains("perform Name:Reply…"))
        XCTAssertTrue(ui.log.contains("set reply=nice"))
        // React and edit find it the same way.
        ui.log = []
        try a.react(chat, guid: "P1", part: 0, kind: "love", emoji: nil, remove: false, hint: hint)
        XCTAssertEqual(ui.log.filter { $0.hasPrefix("perform") }, ["perform Name:Heart"])
        // No hint (an older serve): as before, the selected bubble or nothing.
        XCTAssertThrowsError(try a.reply(chat, guid: "P1", part: 0, text: "x")) { e in
            XCTAssertEqual((e as? BanterError)?.message, "find the selected bubble: no bubble")
        }
    }

    func testAPhotoAmongSeveralAtTheSameMinute() throws {
        let ui = FakeUI()
        let els = inView(ui, [("first", "Someone, Includes picture, 4:51 PM", -200, false),
                              ("second", "Someone, Includes picture, 4:51 PM", -5, false),
                              ("third", "Someone, Includes picture, 4:51 PM", 190, false)])
        let a = actions(ui)
        // All three of the minute's in view: the ordinal says which.
        var hint = MessageHint(date: Self.at("16:51"), fromMe: false, attachment: true, ordinal: 2, count: 3)
        try a.react(chat, guid: "P2", part: 0, kind: "love", emoji: nil, remove: false, hint: hint)
        XCTAssertEqual(a.pickInViewName(hint, ui), "third")
        // Some scrolled away: the one in the middle, where Messages put the linked message.
        hint.count = 5; hint.ordinal = 3
        XCTAssertEqual(a.pickInViewName(hint, ui), "second")
        // Nothing clearly in the middle: refused rather than guessed.
        ui.inView[1].offset = 150
        XCTAssertThrowsError(try a.reply(chat, guid: "P2", part: 0, text: "x", hint: hint)) { e in
            XCTAssertEqual((e as? BanterError)?.message,
                           "find the selected bubble: find the linked bubble: Messages UI: Messages selected no bubble, and 3 in view look like the message")
        }
        XCTAssertFalse(ui.log.contains { $0.hasPrefix("set reply") })
        _ = els
    }

    func testAStaleTextSelectionIsNotTakenForAPhoto() throws {
        let ui = FakeUI()
        let text = ui.bubble("P3", actions: ["Name:Heart\nTarget:0x0"])
        text.label = "Someone, an earlier text, 4:51 PM"
        let els = inView(ui, [("photo", "Someone, Includes picture, 4:51 PM", 0, false)])
        let a = actions(ui)
        try a.react(chat, guid: "P3", part: 0, kind: "love", emoji: nil, remove: false,
                    hint: MessageHint(date: Self.at("16:51"), fromMe: false, attachment: true))
        XCTAssertEqual(ui.log.filter { $0.hasPrefix("perform") }, ["perform Name:Heart"])
        XCTAssertEqual(a.pickInViewName(MessageHint(date: Self.at("16:51"), fromMe: false, attachment: true), ui), "photo")
        // A text part's own selection is taken as before.
        XCTAssertEqual(try a.linkedBubble(MessageHint(date: Self.at("16:51"), fromMe: false)).name, "bubble P3")
        _ = els
    }

    func testMarkReadWaitsOutARowWithNoActions() throws {
        // The stand-in Accessibility gives for a row out of view, or one mid-update, offers nothing.
        let ui = FakeUI()
        ui.convSequence = [[], ["AXPress"]]
        let a = UIRichActions(ui: ui)
        try a.markRead(chat)
        XCTAssertTrue(ui.log.contains("conv Name:Mark as Read"))
        XCTAssertTrue(ui.log.contains("restore list"))
        ui.convActions = ["AXPress"]
        XCTAssertThrowsError(try a.markRead(chat)) { e in
            XCTAssertEqual((e as? BanterError)?.message,
                           "find Mark as Read: Messages UI: the conversation offers no Mark as Read action (it offers: none)")
        }
    }

    func testMarkReadNeverActsOnANewMessage() throws {
        let ui = FakeUI()
        ui.chatOpensNewMessage = true
        let a = UIRichActions(ui: ui)
        XCTAssertThrowsError(try a.markRead(chat)) { e in
            XCTAssertEqual((e as? BanterError)?.message, "open the chat: Messages UI: Messages opened a New Message instead of the conversation")
        }
        XCTAssertTrue(ui.log.contains("discard"))
        XCTAssertFalse(ui.composeOpen)
        XCTAssertFalse(ui.log.contains { $0.hasPrefix("conv") })
        // Its newest message's link shows the conversation.
        ui.linkedChats["L1"] = chat.guid
        try a.markRead(chat, latest: "L1")
        XCTAssertTrue(ui.log.contains("open imessage:open?message-guid=p:0/L1"))
        XCTAssertTrue(ui.log.contains("conv Name:Mark as Read"))
        // Typing never types into it either.
        ui.log = []
        ui.openChat = nil
        XCTAssertThrowsError(try a.setTyping(chat, on: true))
        XCTAssertFalse(ui.log.contains("set compose= "))
    }

    func testLinksAndScriptIDs() {
        // Same shape as Beeper's deep links (scheme and path, no host).
        XCTAssertEqual(MessagesLink.message(guid: "ABC-1", part: 2).url, "imessage:open?message-guid=p:2/ABC-1")
        XCTAssertEqual(MessagesLink.chat(group).url, "imessage:open?groupid=chat9")
        XCTAssertEqual(MessagesLink.chat(chat).url, "imessage:open?address=%2B14155550101")
        XCTAssertEqual(chat.appleScriptIDs.prefix(2), ["any;-;+14155550101", "iMessage;-;+14155550101"])
        XCTAssertTrue(group.appleScriptIDs.contains("iMessage;+;chat9"))
        XCTAssertEqual(ChatTarget(json: chat.json), chat)
    }

    func testReactUsesTheBubblesOwnTapbackAction() throws {
        let ui = FakeUI()
        _ = ui.bubble("G1", actions: ["Name:React\nTarget:0x0", "Name:Heart\nTarget:0x0"])
        let a = UIRichActions(ui: ui)
        try a.react(chat, guid: "G1", part: 0, kind: "love", emoji: nil, remove: false)
        XCTAssertEqual(ui.log.filter { $0.hasPrefix("perform") }, ["perform Name:Heart"])
        XCTAssertTrue(ui.log.contains("open imessage:open?message-guid=p:0/G1"))
    }

    func testReactThroughPickerAndRemove() throws {
        let ui = FakeUI()
        _ = ui.bubble("G2", part: 1, actions: ["Name:React\nTarget:0x0"])
        let a = UIRichActions(ui: ui)
        try a.react(chat, guid: "G2", part: 1, kind: "laugh", emoji: nil, remove: false)
        XCTAssertEqual(ui.tapbacks["ha"]?.selected, true)
        try a.react(chat, guid: "G2", part: 1, kind: "laugh", emoji: nil, remove: true)
        XCTAssertEqual(ui.tapbacks["ha"]?.selected, false)
        // Already in the asked state: nothing pressed.
        let presses = ui.log.filter { $0.hasPrefix("press") }.count
        try a.react(chat, guid: "G2", part: 1, kind: "laugh", emoji: nil, remove: true)
        XCTAssertEqual(ui.log.filter { $0.hasPrefix("press") }.count, presses)
        XCTAssertThrowsError(try a.react(chat, guid: "G2", part: 1, kind: "emoji", emoji: "🦊", remove: false)) { e in
            XCTAssertEqual((e as? BanterError)?.reason, "not_built")
        }
        XCTAssertThrowsError(try a.react(chat, guid: "missing", part: 0, kind: "love", emoji: nil, remove: false))
    }

    func testReplyAndEditKeepTheDraft() throws {
        let ui = FakeUI()
        _ = ui.bubble("G3", actions: ["Name:Reply\nTarget:0x0"])
        try ui.open(.chat(chat))
        ui.drafts[chat.guid]?.value = "half-written thought"
        let a = UIRichActions(ui: ui)
        try a.reply(chat, guid: "G3", part: 0, text: "threaded answer")
        XCTAssertTrue(ui.log.contains("set reply=threaded answer"))
        XCTAssertTrue(ui.log.contains("return reply"))
        XCTAssertEqual(ui.drafts[chat.guid]?.value, "half-written thought")

        _ = ui.bubble("G4", actions: [])
        try a.edit(chat, guid: "G4", part: 0, text: "fixed typo")
        XCTAssertTrue(ui.log.contains("menu"))
        XCTAssertTrue(ui.log.contains("set reply=fixed typo"))
        XCTAssertEqual(ui.drafts[chat.guid]?.value, "half-written thought")
    }

    func testUnsendNeedsMessagesToOfferIt() throws {
        let ui = FakeUI()
        _ = ui.bubble("G5", actions: ["Name:Undo Send\nTarget:0x0"])
        _ = ui.bubble("G6", actions: ["Name:Reply\nTarget:0x0"])
        let a = UIRichActions(ui: ui)
        try a.unsend(chat, guid: "G5", part: 0)
        XCTAssertTrue(ui.log.contains("perform Name:Undo Send"))
        XCTAssertThrowsError(try a.unsend(chat, guid: "G6", part: 0)) { e in XCTAssertEqual((e as? BanterError)?.kind, "refused") }
    }

    func testMarkReadAndTypingNeverClobberADraft() throws {
        let ui = FakeUI()
        let a = UIRichActions(ui: ui)
        try a.markRead(chat)
        XCTAssertTrue(ui.log.contains("conv Name:Mark as Read"))
        ui.convActions = ["Name:Mark as Unread\nTarget:0x0"]
        try a.markRead(chat) // already read: no action
        XCTAssertEqual(ui.log.filter { $0.hasPrefix("conv") }.count, 1)

        try a.setTyping(chat, on: true)
        XCTAssertEqual(ui.drafts[chat.guid]?.value, " ")
        try a.setTyping(chat, on: false)
        XCTAssertEqual(ui.drafts[chat.guid]?.value, "")
        ui.drafts[chat.guid]?.value = "my own words"
        try a.setTyping(chat, on: true)
        try a.setTyping(chat, on: false)
        XCTAssertEqual(ui.drafts[chat.guid]?.value, "my own words")

        ui.typing = true
        XCTAssertEqual(a.typingStatus()?.chat, chat.guid)
        XCTAssertEqual(a.typingStatus()?.active, true)
        ui.openChat = "someone else"
        XCTAssertEqual(a.typingStatus()?.active, false)
    }

    func testReplyFindsTheEllipsisTitledAction() throws {
        // macOS 26.7 titles the bubble's action "Reply…"; ChatKit's string is "Reply".
        let ui = FakeUI()
        _ = ui.bubble("G7", actions: ["AXPress", "AXShowMenu", "Name:Heart\nTarget:0x0\nSelector:(null)",
                                     "Name:Tapback Details…\nTarget:0x0\nSelector:(null)",
                                     "Name:Reply…\nTarget:0x0\nSelector:(null)"])
        let a = UIRichActions(ui: ui)
        try a.reply(chat, guid: "G7", part: 0, text: "threaded answer")
        XCTAssertTrue(ui.log.contains("perform Name:Reply…"))
        XCTAssertTrue(ui.log.contains("set reply=threaded answer"))
        XCTAssertTrue(ui.log.contains("return reply"))
        XCTAssertEqual(UIRichActions<FakeUI>.match(["Name:Mark as Read…\nTarget:0x0"], ["Mark as Read"]), "Name:Mark as Read…\nTarget:0x0")
        XCTAssertEqual(UIRichActions<FakeUI>.match(["Reply..."], ["Reply…"]), "Reply...")
        XCTAssertNil(UIRichActions<FakeUI>.match(["Name:Replying\nTarget:0x0"], ["Reply"]))
    }

    func testReplyFallsBackToTheMenuAndNeverTypesIntoTheChat() throws {
        // macOS 26.7.3: performing the bubble's Reply… does nothing in the background, and the
        // focused field is the chat's own composer. The menu's Reply… opens the reply view.
        let ui = FakeUI()
        ui.replyActionWorks = false
        ui.focused = FakeUI.El("chat composer")
        _ = ui.bubble("G10", actions: ["AXShowMenu", "Name:Reply…\nTarget:0x0\nSelector:(null)"])
        try ui.open(.chat(chat))
        ui.drafts[chat.guid]?.value = "half-written thought"
        let a = UIRichActions(ui: ui)
        try a.reply(chat, guid: "G10", part: 0, text: "threaded answer")
        XCTAssertEqual(ui.log.filter { $0.hasPrefix("perform") || $0.hasPrefix("menu") || $0.hasPrefix("press") },
                       ["perform Name:Reply…", "menu", "press menu Reply…"])
        XCTAssertTrue(ui.log.contains("set reply=threaded answer"))
        XCTAssertTrue(ui.log.contains("return reply"))
        XCTAssertFalse(ui.log.contains { $0.hasPrefix("set chat composer") || $0 == "return chat composer" })
        XCTAssertTrue(ui.log.contains("cancel reply view"))
        XCTAssertEqual(ui.drafts[chat.guid]?.value, "half-written thought")

        // Neither route opens it: nothing is typed anywhere, and the error says so.
        ui.menuOffersReply = false
        ui.log = []
        XCTAssertThrowsError(try a.reply(chat, guid: "G10", part: 0, text: "x")) { e in
            XCTAssertEqual((e as? BanterError)?.message,
                           "find the menu's Reply item: Messages UI: menu item Reply not found (the bubble offers: Reply…)")
            XCTAssertEqual((e as? BanterError)?.reason, "not_sent") // nothing typed: a retry may try again
        }
        XCTAssertFalse(ui.log.contains { $0.hasPrefix("set") || $0.hasPrefix("return") })
    }

    func testInternalErrorsNameTheFailedStep() {
        let ui = FakeUI()
        ui.menuOffersReply = false
        _ = ui.bubble("G8", actions: ["AXPress", "Name:Heart\nTarget:0x0", "Name:Forward…\nTarget:0x0"])
        let a = UIRichActions(ui: ui)
        XCTAssertThrowsError(try a.reply(chat, guid: "G8", part: 0, text: "secret words")) { e in
            let b = e as? BanterError
            XCTAssertEqual(b?.kind, "internal")
            XCTAssertEqual(b?.message, "find the menu's Reply item: Messages UI: menu item Reply not found (the bubble offers: Heart, Forward…)")
            XCTAssertFalse(b?.message.contains("secret") ?? true)
        }
        XCTAssertThrowsError(try a.reply(chat, guid: "missing", part: 0, text: "x")) { e in
            XCTAssertEqual((e as? BanterError)?.message, "find the selected bubble: no bubble")
        }
        XCTAssertThrowsError(try a.react(chat, guid: "G8", part: 0, kind: "love", emoji: nil, remove: true)) { e in
            XCTAssertEqual((e as? BanterError)?.message,
                           "find the React action: Messages UI: the bubble offers no React or Tapback… action (it offers: Heart, Forward…)")
        }
    }

    func testDownloadPressesTheBubbleThatNamesTheFile() throws {
        let ui = FakeUI()
        let photo = ui.bubble("G20", part: 1, actions: ["AXPress", "AXShowMenu"])
        photo.label = "Someone, Image attached, IMG_0001.HEIC, Image, 4:51 PM"
        let other = ui.bubble("G20", part: 2, actions: ["AXPress", "AXShowMenu"])
        other.label = "Someone, Image attached, IMG_0002.HEIC, Image, 4:51 PM"
        try ui.open(.chat(chat))
        ui.drafts[chat.guid]?.value = "half-written thought"
        let a = UIRichActions(ui: ui)
        try a.download(chat, guid: "G20", part: 1, name: "IMG_0001.HEIC")
        XCTAssertEqual(ui.log.filter { $0.hasPrefix("press") }, ["press bubble G20"])
        XCTAssertTrue(photo.label.contains("Includes picture"))
        XCTAssertTrue(other.label.contains("IMG_0002.HEIC"))
        XCTAssertEqual(ui.drafts[chat.guid]?.value, "half-written thought")

        // The link selected some other bubble: the one naming the file is pressed instead.
        ui.log = []
        try a.download(chat, guid: "G20", part: 1, name: "IMG_0002.HEIC")
        XCTAssertTrue(other.label.contains("Includes picture"))
    }

    func testDownloadReportsMessagesAlertAndDismissesIt() throws {
        let ui = FakeUI()
        let photo = ui.bubble("G21", actions: ["AXPress"])
        photo.label = "Someone, Image attached, IMG_0003.HEIC, Image, 9:02 AM"
        ui.downloadFails = true
        let a = UIRichActions(ui: ui)
        XCTAssertThrowsError(try a.download(chat, guid: "G21", part: 0, name: "IMG_0003.HEIC")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "unconfirmed")
            XCTAssertEqual((e as? BanterError)?.reason, "download_failed")
        }
        XCTAssertFalse(ui.alertOpen)
        XCTAssertEqual(ui.log.filter { $0.hasPrefix("press") }, ["press bubble G21", "press alert OK"])

        // No bubble names the file: nothing is pressed, and the step is named.
        ui.log = []
        XCTAssertThrowsError(try a.download(chat, guid: "G21", part: 0, name: "IMG_9999.HEIC")) { e in
            XCTAssertEqual((e as? BanterError)?.message, "find the attachment's bubble: Messages UI: no bubble in view names the file")
        }
        XCTAssertFalse(ui.log.contains { $0.hasPrefix("press") })
    }

    func testAgentLogLineCarriesTheCause() {
        let ok = JSON.object([("result", .object([("state", .string("performed"))]))])
        XCTAssertEqual(AgentService.logLine(op: "reply", reply: ok), "reply: performed")
        let err = JSON.object([("error", .object([("kind", .string("internal")), ("message", .string("find the reply field: Messages UI: the focused text field not found"))]))])
        XCTAssertEqual(AgentService.logLine(op: "reply", reply: err), "reply: internal: find the reply field: Messages UI: the focused text field not found")
    }
}

extension UIRichActions where UI == FakeUI {
    func pickInViewName(_ hint: MessageHint, _ ui: FakeUI) -> String? {
        if case .one(let el) = pickInView(hint) { return el.name }
        return nil
    }
}
