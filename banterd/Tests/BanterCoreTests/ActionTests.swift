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
        case .message(let guid, let part): current = cells["p:\(part)/\(guid)"]
        case .chat(let t): openChat = t.guid; if drafts[t.guid] == nil { drafts[t.guid] = El("composer") }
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
    func selectedConversationActions() throws -> [String] { convActions }
    func performOnSelectedConversation(action: String) throws { log.append("conv \(action.split(separator: "\n").first ?? "")") }
    func cancelOverlays() { if replyOpen { log.append("cancel reply view") }; replyOpen = false }
    func transcriptShowsTyping() -> Bool? { typing }
    func selectedChatTitle() -> String? { openChat }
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

    func testLinksAndScriptIDs() {
        // Same shape as Beeper's deep links (scheme and path, no host).
        XCTAssertEqual(MessagesLink.message(guid: "ABC-1", part: 2).url, "imessage:open?message-guid=p:2/ABC-1")
        XCTAssertEqual(MessagesLink.chat(group).url, "imessage:open?groupid=chat9")
        XCTAssertEqual(MessagesLink.chat(chat).url, "imessage:open?address=+14155550101")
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
