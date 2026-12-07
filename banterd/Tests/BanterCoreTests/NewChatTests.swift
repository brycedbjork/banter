import XCTest
@testable import BanterCore

/// Starting conversations: handles, finding the chat Messages would reuse, chat.create through
/// agent, and the New Message driven through a fake Messages window. Made-up numbers only.
final class NewChatTests: XCTestCase {

    func connect(_ f: Fixture, _ sender: MessageSender, _ rich: RichActions, session: SessionState = WriteTests.unlocked) -> Writes {
        let service = AgentService(sender: sender, rich: rich, session: { session })
        let path = f.paths.agentSocket
        Thread.detachNewThread { try? service.serve(socketPath: path) }
        let client = AgentClient(path: path)
        for _ in 0..<50 where (try? client.call("ping", timeout: 1)) == nil { Thread.sleep(forTimeInterval: 0.05) }
        let w = Writes(paths: f.paths, agent: client, clientIDs: ClientIDStore(path: f.paths.clientIDs)) { try f.store() }
        w.deadlineScale = 0.2
        return w
    }

    // MARK: handles

    func testHandlesNormalizeAsChatDBStoresThem() {
        XCTAssertEqual(Handles.normalize("(415) 555-0101"), "+14155550101")
        XCTAssertEqual(Handles.normalize("1 415 555 0101"), "+14155550101")
        XCTAssertEqual(Handles.normalize("+44 20 7946 0958"), "+442079460958")
        XCTAssertEqual(Handles.normalize(" Ben@Example.com "), "ben@example.com")
        XCTAssertEqual(Handles.normalize("72166"), "72166")
        XCTAssertEqual(Handles.normalize("tel:+14155550101"), "+14155550101")
        XCTAssertEqual(Handles.normalize("mailto:ben@example.com"), "ben@example.com")
        XCTAssertNil(Handles.normalize("Ada Example"))
        XCTAssertNil(Handles.normalize("ben@"))
        XCTAssertNil(Handles.normalize("12"))
        XCTAssertNil(Handles.normalize("+1 415 +555"))
        XCTAssertEqual(Handles.key("+14155550101"), Handles.key("(415) 555-0101"))
        XCTAssertEqual(try Handles.parse(["(415) 555-0101", "+14155550101", "ben@example.com"]), ["+14155550101", "ben@example.com"])
        XCTAssertThrowsError(try Handles.parse(["+14155550101", "Ada"])) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "bad_request")
            // Which one, by position: the text itself never goes in an error.
            XCTAssertFalse((e as? BanterError)?.message.contains("Ada") ?? true)
        }
        XCTAssertThrowsError(try Handles.parse([]))
    }

    func testFindsTheChatMessagesWouldReuse() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let s = try f.store()
        XCTAssertEqual(try s.findChat(handles: ["+14155550101"]), c.adaChat)
        XCTAssertEqual(try s.findChat(handles: [Handles.normalize("(415) 555-0101")!]), c.adaChat)
        XCTAssertEqual(try s.findChat(handles: ["BEN@example.com"]), c.benChat)
        // A group needs exactly its people, in any order.
        XCTAssertEqual(try s.findChat(handles: [c.cleo, c.ada]), c.group)
        XCTAssertNil(try s.findChat(handles: [c.ada, c.cleo, c.ben]))
        // Cléo is only in the group: alone she has no chat yet.
        XCTAssertNil(try s.findChat(handles: [c.cleo]))
        // Of two 1:1 chats with one number, the one with the newer message.
        try f.chat("SMS;-;+14155550101", identifier: c.ada, service: "SMS", handles: [c.ada])
        try f.message(c.adaChat, .init(text: "older", fromMe: true))
        try f.message("SMS;-;+14155550101", .init(text: "newer", fromMe: true))
        XCTAssertEqual(try f.store().findChat(handles: [c.ada]), "SMS;-;+14155550101")
    }

    // MARK: chat.create

    func testChatCreateReusesAnExistingGroup() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let sender = FakeSender(f)
        let rich = ComposingRich(f)
        let w = connect(f, sender, rich)
        let r = try w.createChat(to: ["(415) 555-0103", c.ada], text: "who's driving", clientID: "c-1")
        XCTAssertEqual(r["state"]?.string, "confirmed")
        XCTAssertEqual(r["created"]?.bool, false)
        XCTAssertEqual(r["chat"]?["chat"]?.string, c.group)
        XCTAssertEqual(r["message"]?["parts"]?[0]?["text"]?.string, "who's driving")
        XCTAssertEqual(sender.texts.map { $0.0 }, [c.group])
        XCTAssertTrue(rich.composed.isEmpty)
    }

    func testChatCreateStartsANewGroupAndConfirmsIt() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let sender = FakeSender(f)
        let rich = ComposingRich(f)
        let w = connect(f, sender, rich)
        let r = try w.createChat(to: ["Ben@Example.com", "+1 415 555 0103"], text: "dinner friday?", clientID: "c-2")
        XCTAssertEqual(r["state"]?.string, "confirmed")
        XCTAssertEqual(r["created"]?.bool, true)
        XCTAssertEqual(r["chat"]?["is_group"]?.bool, true)
        XCTAssertEqual(Set((r["chat"]?["participants"]?.array ?? []).compactMap { $0["handle"]?.string }), [c.ben, c.cleo])
        XCTAssertEqual(r["message"]?["parts"]?[0]?["text"]?.string, "dinner friday?")
        XCTAssertEqual(rich.composed, [[c.ben, c.cleo]])
        XCTAssertTrue(sender.texts.isEmpty)
        // A retry with the same client_id answers the same and composes nothing more.
        let again = try w.createChat(to: [c.ben, c.cleo], text: "dinner friday?", clientID: "c-2")
        XCTAssertEqual(again["chat"]?["chat"]?.string, r["chat"]?["chat"]?.string)
        XCTAssertEqual(rich.composed.count, 1)
        // Now the group exists, a new request finds it instead.
        let next = try w.createChat(to: [c.cleo, c.ben], text: "8pm", clientID: "c-3")
        XCTAssertEqual(next["created"]?.bool, false)
        XCTAssertEqual(rich.composed.count, 1)
    }

    func testChatCreateDryRunSendsNothing() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let rich = ComposingRich(f)
        let w = connect(f, FakeSender(f), rich)
        let before = try f.store().maxRowID()
        let r = try w.createChat(to: [c.ben, c.cleo], text: "dry", clientID: "c-4", dryRun: true)
        XCTAssertEqual(r["state"]?.string, "dry_run")
        XCTAssertEqual(r["service"]?.string, "iMessage")
        XCTAssertEqual(r["recipients"]?.int, 2)
        XCTAssertEqual(try f.store().maxRowID(), before)
    }

    func testChatCreateNeedsTheGrantOnlyForANewChat() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        var session = WriteTests.unlocked
        session.accessibilityTrusted = false
        let w = connect(f, FakeSender(f), ComposingRich(f), session: session)
        XCTAssertThrowsError(try w.createChat(to: [c.ben, c.cleo], text: "hi", clientID: "c-5")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "unavailable")
            XCTAssertEqual((e as? BanterError)?.reason, "no_grant")
        }
        // An existing chat is a plain send, which needs no Accessibility.
        XCTAssertEqual(try w.createChat(to: [c.ada], text: "hi", clientID: "c-6")["created"]?.bool, false)
        XCTAssertThrowsError(try w.createChat(to: ["Ada"], text: "hi", clientID: "c-7")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "bad_request")
        }
    }

    func testRefusalsCarryTheirDetailsAcrossTheSocket() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let rich = ComposingRich(f)
        rich.refuse = BanterError("refused", "not everyone here has iMessage", reason: "not_imessage",
                                  extra: [("sms_available", .bool(true)), ("service", .string("SMS"))])
        let w = connect(f, FakeSender(f), rich)
        XCTAssertThrowsError(try w.createChat(to: [c.ben, c.cleo], text: "hi", clientID: "c-8")) { e in
            let b = e as? BanterError
            XCTAssertEqual(b?.kind, "refused")
            XCTAssertEqual(b?.reason, "not_imessage")
            XCTAssertEqual(b?.json["data"]?["sms_available"]?.bool, true)
        }
        // Refused isn't remembered: the same client_id may try again, with SMS allowed.
        rich.refuse = nil
        XCTAssertEqual(try w.createChat(to: [c.ben, c.cleo], text: "hi", clientID: "c-8", allowSMS: true)["created"]?.bool, true)
        XCTAssertEqual(rich.allowedSMS, [false, true])
    }

    func testServeAnswersFindAndContactSearch() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let server = Server(paths: f.paths, out: LineWriter { _ in }, agent: AgentClient(path: f.paths.agentSocket))
        let found = try server.dispatch("chats.find", .object([("to", .array([.string("(415) 555-0103"), .string(c.ada)]))]))
        XCTAssertEqual(found["chat"]?["chat"]?.string, c.group)
        XCTAssertEqual(try server.dispatch("chats.find", .object([("to", .array([.string(c.cleo)]))]))["chat"], .null)
        XCTAssertThrowsError(try server.dispatch("chats.find", .object([("to", .string(c.ada))])))
        let people = try server.dispatch("contacts.search", .object([("query", .string("cleo"))]))["contacts"]?.array ?? []
        XCTAssertEqual(people.count, 1)
        XCTAssertEqual(people.first?["handles"]?.array?.compactMap { $0.string }, ["+14155550103"])
    }

    // MARK: the New Message, in a fake Messages window

    let strings = MessagesStrings()

    func testComposeFillsToAndTextThenSends() throws {
        let ui = FakeUI()
        let r = try UIRichActions(ui: ui).compose(to: ["+14155550101", "ben@example.com"], text: "dinner?", allowSMS: false, dryRun: false)
        XCTAssertEqual(r, ComposeOutcome(service: "iMessage", recipients: 2, sent: true))
        XCTAssertEqual(ui.log, ["open imessage://open?addresses=%2B14155550101,ben@example.com", "set compose=dinner?", "return compose"])
    }

    func testComposeDryRunStopsBeforeSendAndDiscards() throws {
        let ui = FakeUI()
        let r = try UIRichActions(ui: ui).compose(to: ["+14155550101", "+14155550103"], text: "dry", allowSMS: false, dryRun: true)
        XCTAssertFalse(r.sent)
        XCTAssertEqual(r.recipients, 2)
        XCTAssertFalse(ui.log.contains { $0.hasPrefix("return") })
        XCTAssertTrue(ui.log.contains("set compose=dry"))
        XCTAssertEqual(ui.log.suffix(2), ["set compose=", "discard"])
        XCTAssertFalse(ui.composeOpen)
    }

    func testComposeRefusesSMSUnlessAllowed() throws {
        let ui = FakeUI()
        ui.composePlaceholder = "Text Message • SMS"
        XCTAssertThrowsError(try UIRichActions(ui: ui).compose(to: ["+14155550101"], text: "hi", allowSMS: false, dryRun: false)) { e in
            XCTAssertEqual((e as? BanterError)?.reason, "not_imessage")
        }
        XCTAssertFalse(ui.log.contains("set compose=hi"))
        XCTAssertFalse(ui.composeOpen)
        let r = try UIRichActions(ui: ui).compose(to: ["+14155550101"], text: "hi", allowSMS: true, dryRun: false)
        XCTAssertEqual(r.service, "SMS")
    }

    func testComposeRefusesWhoMessagesCantReach() throws {
        let ui = FakeUI()
        ui.unreachable = ["nobody@example.com"]
        XCTAssertThrowsError(try UIRichActions(ui: ui).compose(to: ["+14155550101", "nobody@example.com"], text: "hi", allowSMS: true, dryRun: false)) { e in
            let b = e as? BanterError
            XCTAssertEqual(b?.reason, "not_registered")
            XCTAssertEqual(b?.json["data"]?["unreachable"]?.array, [.int(1)])
        }
        XCTAssertFalse(ui.composeOpen)
    }

    func testComposeNeverTouchesANewMessageAlreadyOpen() throws {
        let ui = FakeUI()
        ui.composeOpen = true
        XCTAssertThrowsError(try UIRichActions(ui: ui).compose(to: ["+14155550101"], text: "hi", allowSMS: false, dryRun: false)) { e in
            XCTAssertEqual((e as? BanterError)?.reason, "draft_open")
        }
        XCTAssertTrue(ui.log.isEmpty)
        XCTAssertTrue(ui.composeOpen)
    }

    func testComposeDiscardsWhenTheToFieldDoesntTakeEveryone() throws {
        let ui = FakeUI()
        ui.composeTakesRecipients = false
        XCTAssertThrowsError(try UIRichActions(ui: ui).compose(to: ["+14155550101"], text: "hi", allowSMS: false, dryRun: false)) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "internal")
            XCTAssertTrue((e as? BanterError)?.message.hasPrefix("fill the To field") ?? false)
        }
        XCTAssertEqual(ui.log.last, "discard")
    }

    func testRecipientMatching() {
        XCTAssertTrue(ComposeRecipient.matches("+1 (415) 555-0101, +14155550101", "+14155550101"))
        XCTAssertTrue(ComposeRecipient.matches("Ada Example, +14155550101", "+14155550101"))
        XCTAssertTrue(ComposeRecipient.matches("Ben Sample, Ben@Example.com", "ben@example.com"))
        XCTAssertFalse(ComposeRecipient.matches("nobody@example.com, Not registered", "nobody@example.com"))
        XCTAssertFalse(ComposeRecipient.matches("Ada Example, +14155550101", "+14155550103"))
    }
}

/// Stands in for Messages starting a conversation: a New Message to these handles becomes a
/// new chat with the from-me row Messages would write.
final class ComposingRich: RichActions {
    let fixture: Fixture
    var composed: [[String]] = []
    var allowedSMS: [Bool] = []
    var refuse: BanterError?
    init(_ f: Fixture) { fixture = f }
    var isBuilt: Bool { true }
    func react(_ chat: ChatTarget, guid: String, part: Int, kind: String, emoji: String?, remove: Bool, hint: MessageHint?) throws {}
    func reply(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws {}
    func edit(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws {}
    func unsend(_ chat: ChatTarget, guid: String, part: Int, hint: MessageHint?) throws {}
    func markRead(_ chat: ChatTarget, latest: String?) throws {}
    func setTyping(_ chat: ChatTarget, on: Bool) throws {}
    func typingStatus() -> (chat: String?, active: Bool)? { nil }
    func download(_ chat: ChatTarget, guid: String, part: Int, name: String?, hint: MessageHint?) throws {}
    func compose(to handles: [String], text: String, allowSMS: Bool, dryRun: Bool) throws -> ComposeOutcome {
        allowedSMS.append(allowSMS)
        if let refuse { throw refuse }
        if dryRun { return ComposeOutcome(service: "iMessage", recipients: handles.count, sent: false) }
        composed.append(handles)
        let guid = handles.count == 1 ? "any;-;" + handles[0] : "any;+;chat\(Int.random(in: 100_000...999_999))"
        try fixture.chat(guid, identifier: handles.count == 1 ? handles[0] : String(guid.dropFirst(6)), group: handles.count > 1, handles: handles)
        try fixture.message(guid, .init(text: text, fromMe: true))
        return ComposeOutcome(service: "iMessage", recipients: handles.count, sent: true)
    }
}
