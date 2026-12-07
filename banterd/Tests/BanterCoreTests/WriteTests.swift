import XCTest
@testable import BanterCore

/// Stands in for Messages: "sending" writes the from-me row Messages would write.
final class FakeSender: MessageSender {
    let fixture: Fixture
    var texts: [(String, String)] = []
    var files: [(String, String)] = []
    var writeRow = true
    var failFiles = false
    let lock = NSLock()
    init(_ f: Fixture) { fixture = f }

    func sendText(_ chat: ChatTarget, text: String) throws {
        lock.lock(); defer { lock.unlock() }
        texts.append((chat.guid, text))
        if writeRow { try fixture.message(chat.guid, .init(text: text, fromMe: true)) }
    }

    func sendFile(_ chat: ChatTarget, path: String) throws {
        lock.lock(); defer { lock.unlock() }
        files.append((chat.guid, path))
        let data = FileManager.default.contents(atPath: path) ?? Data()
        let m = try fixture.message(chat.guid, .init(fromMe: true))
        try fixture.attach(m.rowid, guid: "OUT-" + UUID().uuidString, name: (path as NSString).lastPathComponent, mime: nil, uti: nil, data: data,
                           transferState: failFiles ? 6 : 5)
        if failFiles { _ = try fixture.db.query("UPDATE message SET error = 25 WHERE ROWID = ?", [.int(m.rowid)]) }
    }
}

final class FakeRich: RichActions {
    let fixture: Fixture
    var calls: [String] = []
    init(_ f: Fixture) { fixture = f }
    var isBuilt: Bool { true }
    var hints: [MessageHint?] = []
    func react(_ chat: ChatTarget, guid: String, part: Int, kind: String, emoji: String?, remove: Bool, hint: MessageHint?) throws {
        calls.append("react \(kind)"); hints.append(hint)
        let k = Int64(Reactions.kinds.firstIndex(of: kind)!)
        try fixture.message(chat.guid, .init(text: "reacted", fromMe: true, assocGUID: "p:\(part)/\(guid)", assocType: (remove ? 3000 : 2000) + k))
    }
    /// The next replies fail as Messages' window does before anything is typed.
    var replyFailures: [BanterError] = []
    func reply(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws {
        if !replyFailures.isEmpty { calls.append("reply failed"); throw replyFailures.removeFirst() }
        calls.append("reply"); hints.append(hint)
        try fixture.message(chat.guid, .init(text: text, fromMe: true, threadGUID: guid, threadPart: "\(part):0:1"))
    }
    func edit(_ chat: ChatTarget, guid: String, part: Int, text: String, hint: MessageHint?) throws {
        calls.append("edit")
        _ = try fixture.db.query("UPDATE message SET text = ?, date_edited = ? WHERE guid = ?", [.text(text), .int(AppleTime.nowChatDB), .text(guid)])
    }
    func unsend(_ chat: ChatTarget, guid: String, part: Int, hint: MessageHint?) throws {
        calls.append("unsend")
        _ = try fixture.db.query("UPDATE message SET message_summary_info = ? WHERE guid = ?", [.blob(SummaryInfo.encode(retracted: [part])), .text(guid)])
    }
    var latest: String?
    func markRead(_ chat: ChatTarget, latest: String?) throws {
        calls.append("markRead"); self.latest = latest
        _ = try fixture.db.query("UPDATE message SET is_read = 1 WHERE ROWID IN (SELECT message_id FROM chat_message_join WHERE chat_id = (SELECT ROWID FROM chat WHERE guid = ?))", [.text(chat.guid)])
    }
    func setTyping(_ chat: ChatTarget, on: Bool) throws { calls.append("typing \(on)") }
    func typingStatus() -> (chat: String?, active: Bool)? { nil }
    func compose(to handles: [String], text: String, allowSMS: Bool, dryRun: Bool) throws -> ComposeOutcome {
        throw BanterError("unavailable", "not here", reason: "not_built")
    }
    /// Messages fetching the file: it lands in Attachments and the row turns to state 5, or 6.
    var downloadFails = false
    func download(_ chat: ChatTarget, guid: String, part: Int, name: String?, hint: MessageHint?) throws {
        calls.append("download \(part) \(name ?? "")")
        let aguid = try fixture.db.query("""
            SELECT a.guid FROM attachment a JOIN message_attachment_join j ON j.attachment_id = a.ROWID JOIN message m ON m.ROWID = j.message_id
            WHERE m.guid = ? AND a.transfer_name = ?
            """, [.text(guid), .text(name ?? "")]).first?.string("guid") ?? ""
        if downloadFails {
            _ = try fixture.db.query("UPDATE attachment SET transfer_state = 6 WHERE guid = ?", [.text(aguid)])
            return
        }
        let dir = fixture.root + "/Library/Messages/Attachments/cd/\(aguid)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Fixture.fakeJPEG("downloaded").write(to: URL(fileURLWithPath: dir + "/" + (name ?? "x")))
        _ = try fixture.db.query("UPDATE attachment SET transfer_state = 5, filename = ? WHERE guid = ?",
                                 [.text("~/Library/Messages/Attachments/cd/\(aguid)/\(name ?? "x")"), .text(aguid)])
    }
}

final class WriteTests: XCTestCase {
    static let unlocked = SessionState(onConsole: true, screenLocked: false, messagesRunning: true, accessibilityTrusted: true, automation: .granted)

    func startAgent(_ f: Fixture, sender: MessageSender, rich: RichActions = NotBuiltRichActions(), session: SessionState = unlocked) -> AgentClient {
        let service = AgentService(sender: sender, rich: rich, session: { session })
        let path = f.paths.agentSocket
        Thread.detachNewThread { try? service.serve(socketPath: path) }
        let client = AgentClient(path: path)
        for _ in 0..<50 where (try? client.call("ping", timeout: 1)) == nil { Thread.sleep(forTimeInterval: 0.05) }
        return client
    }

    func writes(_ f: Fixture, _ agent: AgentClient) -> Writes {
        let w = Writes(paths: f.paths, agent: agent, clientIDs: ClientIDStore(path: f.paths.clientIDs)) { try f.store() }
        w.deadlineScale = 0.2
        return w
    }

    func testSendTextConfirmsAndDedupes() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let sender = FakeSender(f)
        let agent = startAgent(f, sender: sender)
        let w = writes(f, agent)
        let r = try w.sendText(chat: c.adaChat, text: "on my way", clientID: "11111111-aaaa")
        XCTAssertEqual(r["state"]?.string, "confirmed")
        XCTAssertEqual(r["message"]?["parts"]?[0]?["text"]?.string, "on my way")
        XCTAssertEqual(r["message"]?["from_me"]?.bool, true)
        // The same client_id again (a reconnect retry) answers the same and sends nothing.
        let again = try w.sendText(chat: c.adaChat, text: "on my way", clientID: "11111111-aaaa")
        XCTAssertEqual(again, r)
        XCTAssertEqual(sender.texts.count, 1)
        // The socket and its folder are private.
        let mode = { (p: String) in (try? FileManager.default.attributesOfItem(atPath: p)[.posixPermissions] as? NSNumber)?.intValue }
        XCTAssertEqual(mode(f.paths.agentSocket), 0o600)
        XCTAssertEqual(mode(f.paths.runDir), 0o700)
    }

    func testUnconfirmedWhenNoRowAppears() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let sender = FakeSender(f)
        sender.writeRow = false
        let w = writes(f, startAgent(f, sender: sender))
        XCTAssertThrowsError(try w.sendText(chat: c.adaChat, text: "lost", clientID: "u-1")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "unconfirmed")
        }
        // A retry must not send again: it may have gone out.
        XCTAssertThrowsError(try w.sendText(chat: c.adaChat, text: "lost", clientID: "u-1"))
        XCTAssertEqual(sender.texts.count, 1)
    }

    func testAgentDownAndCapabilities() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let w = writes(f, AgentClient(path: f.paths.agentSocket))
        XCTAssertThrowsError(try w.sendText(chat: c.adaChat, text: "x", clientID: "d-1")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "agent_down")
        }
        XCTAssertEqual(AgentClient(path: f.paths.agentSocket).capabilities()["react"], "agent_down")
        XCTAssertThrowsError(try w.sendText(chat: "any;-;nobody", text: "x", clientID: "d-2"))
    }

    func testOnlyGrantsRequestPrompts() throws {
        var session = Self.unlocked
        session.automation = .notDetermined
        var asked = 0
        let service = AgentService(sender: NeverSender(), rich: NotBuiltRichActions(), session: { session },
                                   requestGrants: { asked += 1; session.automation = .granted })
        XCTAssertEqual(try service.handle(op: "capabilities", params: .object([]))["capabilities"]?["send.text"]?.string, "no_grant")
        XCTAssertEqual(asked, 0)
        let r = try service.handle(op: "grants.request", params: .object([]))
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(r["capabilities"]?["send.text"]?.string, "ok")
    }

    func testLockedScreenBlocksRichActionsBeforeTheUI() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let target = try f.message(c.adaChat, .init(text: "hi", sender: c.ada))
        let rich = FakeRich(f)
        var locked = Self.unlocked
        locked.screenLocked = true
        let w = writes(f, startAgent(f, sender: FakeSender(f), rich: rich, session: locked))
        XCTAssertThrowsError(try w.react(chat: c.adaChat, guid: target.guid, part: 0, kind: "love", emoji: nil, remove: false, clientID: "l-1")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "unavailable")
            XCTAssertEqual((e as? BanterError)?.reason, "locked")
        }
        XCTAssertTrue(rich.calls.isEmpty)
    }

    func testNotBuiltRichActions() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let target = try f.message(c.adaChat, .init(text: "hi", sender: c.ada))
        let w = writes(f, startAgent(f, sender: FakeSender(f)))
        XCTAssertThrowsError(try w.react(chat: c.adaChat, guid: target.guid, part: 0, kind: "love", emoji: nil, remove: false, clientID: "n-1")) { e in
            XCTAssertEqual((e as? BanterError)?.reason, "not_built")
        }
    }

    func testRichActionsConfirmAgainstChatDB() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let theirs = try f.message(c.adaChat, .init(text: "dinner?", sender: c.ada))
        let mine = try f.message(c.adaChat, .init(text: "sure", fromMe: true, date: AppleTime.nowChatDB))
        let rich = FakeRich(f)
        let w = writes(f, startAgent(f, sender: FakeSender(f), rich: rich))

        let r = try w.react(chat: c.adaChat, guid: theirs.guid, part: 0, kind: "love", emoji: nil, remove: false, clientID: "r-1")
        XCTAssertEqual(r["state"]?.string, "confirmed")
        XCTAssertEqual(r["message"]?["reactions"]?[0]?["kind"]?.string, "love")
        XCTAssertEqual(r["message"]?["reactions"]?[0]?["from_me"]?.bool, true)

        let rep = try w.reply(chat: c.adaChat, guid: theirs.guid, part: 0, text: "yes!", clientID: "r-2")
        XCTAssertEqual(rep["message"]?["reply_to"]?["guid"]?.string, theirs.guid)

        let ed = try w.edit(guid: mine.guid, part: 0, text: "sure!!", clientID: "r-3")
        XCTAssertEqual(ed["state"]?.string, "confirmed")

        let un = try w.unsend(guid: mine.guid, part: 0, clientID: "r-4")
        XCTAssertEqual(un["message"]?["unsent_parts"]?.array, [.int(0)])

        let mr = try w.markRead(chat: c.adaChat, clientID: "r-5")
        XCTAssertEqual(mr["chat"]?["unread"]?.int, 0)

        XCTAssertEqual(try w.setTyping(chat: c.adaChat, on: true)["state"]?.string, "best_effort")
        XCTAssertEqual(rich.calls, ["react love", "reply", "edit", "unsend", "markRead", "typing true"])
    }

    func testARetryRunsAgainWhenNothingWasSent() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let theirs = try f.message(c.adaChat, .init(text: "dinner?", sender: c.ada))
        let rich = FakeRich(f)
        rich.replyFailures = [BanterError("internal", "find the selected bubble: Messages UI: not found", reason: "not_sent")]
        let w = writes(f, startAgent(f, sender: FakeSender(f), rich: rich))
        XCTAssertThrowsError(try w.reply(chat: c.adaChat, guid: theirs.guid, part: 0, text: "yes!", clientID: "n-1")) { e in
            XCTAssertEqual((e as? BanterError)?.reason, "not_sent")
        }
        // Nothing went out, so the same client_id tries again rather than getting the failure back.
        let r = try w.reply(chat: c.adaChat, guid: theirs.guid, part: 0, text: "yes!", clientID: "n-1")
        XCTAssertEqual(r["state"]?.string, "confirmed")
        XCTAssertEqual(rich.calls, ["reply failed", "reply"])

        // A failure after typing may have sent it: a retry gets that failure back and does nothing.
        rich.replyFailures = [BanterError("internal", "press Return in the reply field: Messages UI: refused")]
        XCTAssertThrowsError(try w.reply(chat: c.adaChat, guid: theirs.guid, part: 0, text: "and you?", clientID: "n-2"))
        XCTAssertThrowsError(try w.reply(chat: c.adaChat, guid: theirs.guid, part: 0, text: "and you?", clientID: "n-2"))
        XCTAssertEqual(rich.calls, ["reply failed", "reply", "reply failed"])
    }

    func testRichActionsTellTheAgentWhatAPhotoLooksLike() throws {
        // Messages' link scrolls to a photo without selecting it: the agent finds the bubble by
        // its time, side and kind, and which of the minute's photos it is.
        let f = try Fixture()
        let c = try f.standardCast()
        let minute = Calendar.current.dateInterval(of: .minute, for: Date().addingTimeInterval(-3600))!.start
        let first = try f.message(c.adaChat, .init(text: "look", sender: c.ada, date: AppleTime.chatDBValue(from: minute.addingTimeInterval(5))))
        try f.attach(first.rowid, guid: "A-1", name: "one.png", mime: "image/png", uti: "public.png", data: Fixture.fakeJPEG("1"))
        let second = try f.message(c.adaChat, .init(sender: c.ada, date: AppleTime.chatDBValue(from: minute.addingTimeInterval(20))))
        try f.attach(second.rowid, guid: "A-2", name: "two.png", mime: "image/png", uti: "public.png", data: Fixture.fakeJPEG("2"))
        _ = try f.message(c.adaChat, .init(text: "mine", fromMe: true, date: AppleTime.chatDBValue(from: minute.addingTimeInterval(30))))
        let rich = FakeRich(f)
        let w = writes(f, startAgent(f, sender: FakeSender(f), rich: rich))
        let photoPart = try XCTUnwrap(try f.store().message(guid: second.guid)?["parts"]?.array?.first { $0["kind"]?.string == "attachment" }?["index"]?.int)
        _ = try w.reply(chat: c.adaChat, guid: second.guid, part: Int(photoPart), text: "nice", clientID: "h-1")
        let hint = try XCTUnwrap(rich.hints.last ?? nil)
        XCTAssertTrue(hint.attachment)
        XCTAssertEqual(hint.fromMe, false)
        XCTAssertEqual(hint.name, "two.png")
        XCTAssertEqual(hint.ordinal, 1)
        XCTAssertEqual(hint.count, 2)
        XCTAssertEqual(hint.date.map { Int($0.timeIntervalSince1970) }, Int(minute.addingTimeInterval(20).timeIntervalSince1970))
        // A text part says so.
        _ = try w.react(chat: c.adaChat, guid: first.guid, part: 0, kind: "like", emoji: nil, remove: false, clientID: "h-2")
        let text = try XCTUnwrap(rich.hints.last ?? nil)
        XCTAssertFalse(text.attachment)
        // markRead names the chat's newest message, for when the chat's link opens a New Message.
        _ = try w.markRead(chat: c.adaChat, clientID: "h-3")
        XCTAssertNotNil(rich.latest)
    }

    func testAttachmentDownloadConfirmsTheFile() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let m = try f.message(c.adaChat, .init(text: "look", sender: c.ada))
        try f.attach(m.rowid, guid: "A-ON", name: "IMG_0001.HEIC", mime: "image/heic", uti: "public.heic", data: Fixture.fakeJPEG("here"))
        try f.attach(m.rowid, guid: "A-OFF", name: "IMG_0002.HEIC", mime: "image/heic", uti: "public.heic", data: nil, transferState: 0)
        let rich = FakeRich(f)
        let w = writes(f, startAgent(f, sender: FakeSender(f), rich: rich))

        // Already on the Mac: answered without touching Messages.
        let here = try w.downloadAttachment(guid: "A-ON", clientID: "d-1")
        XCTAssertEqual(here["state"]?.string, "confirmed")
        XCTAssertTrue(rich.calls.isEmpty)

        let before = try f.store().message(guid: m.guid)
        XCTAssertEqual(before?["parts"]?[2]?["attachment"]?["available"]?.bool, false)
        let r = try w.downloadAttachment(guid: "A-OFF", clientID: "d-2")
        XCTAssertEqual(r["state"]?.string, "confirmed")
        XCTAssertEqual(r["attachment"]?.string, "A-OFF")
        XCTAssertEqual(r["message"]?["parts"]?[2]?["attachment"]?["available"]?.bool, true)
        XCTAssertEqual(rich.calls, ["download 2 IMG_0002.HEIC"])
        // A repeat answers as the first did.
        XCTAssertEqual(try w.downloadAttachment(guid: "A-OFF", clientID: "d-2")["state"]?.string, "confirmed")
        XCTAssertEqual(rich.calls.count, 1)

        XCTAssertThrowsError(try w.downloadAttachment(guid: "nope", clientID: "d-3")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "not_found")
        }
    }

    func testAttachmentDownloadFailsAndLocked() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let m = try f.message(c.adaChat, .init(sender: c.ada))
        try f.attach(m.rowid, guid: "A-X", name: "IMG_0003.HEIC", mime: "image/heic", uti: "public.heic", data: nil, transferState: 0)
        let rich = FakeRich(f)
        rich.downloadFails = true
        let w = writes(f, startAgent(f, sender: FakeSender(f), rich: rich))
        XCTAssertThrowsError(try w.downloadAttachment(guid: "A-X", clientID: "x-1")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "unconfirmed")
            XCTAssertEqual((e as? BanterError)?.reason, "download_failed")
        }

        let g = try Fixture()
        let gc = try g.standardCast()
        let gm = try g.message(gc.adaChat, .init(sender: gc.ada))
        try g.attach(gm.rowid, guid: "A-L", name: "IMG_0004.HEIC", mime: "image/heic", uti: "public.heic", data: nil, transferState: 0)
        let locked = SessionState(onConsole: true, screenLocked: true, messagesRunning: true, accessibilityTrusted: true, automation: .granted)
        let lrich = FakeRich(g)
        let lw = writes(g, startAgent(g, sender: FakeSender(g), rich: lrich, session: locked))
        XCTAssertThrowsError(try lw.downloadAttachment(guid: "A-L", clientID: "l-1")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "unavailable")
            XCTAssertEqual((e as? BanterError)?.reason, "locked")
        }
        XCTAssertTrue(lrich.calls.isEmpty)
    }

    func testMessagesRulesAreRefusedBeforeActing() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let theirs = try f.message(c.adaChat, .init(text: "theirs", sender: c.ada))
        let old = try f.message(c.adaChat, .init(text: "old", fromMe: true, date: AppleTime.nowChatDB - 3_600_000_000_000))
        let sms = try f.message(c.adaChat, .init(text: "sms", fromMe: true, service: "SMS", date: AppleTime.nowChatDB))
        let rich = FakeRich(f)
        let w = writes(f, startAgent(f, sender: FakeSender(f), rich: rich))
        for (guid, id) in [(theirs.guid, "x1"), (old.guid, "x2"), (sms.guid, "x3")] {
            XCTAssertThrowsError(try w.edit(guid: guid, part: 0, text: "new", clientID: id)) { e in XCTAssertEqual((e as? BanterError)?.kind, "refused") }
        }
        XCTAssertThrowsError(try w.unsend(guid: old.guid, part: 0, clientID: "x4")) { e in XCTAssertEqual((e as? BanterError)?.kind, "refused") }
        XCTAssertThrowsError(try w.react(chat: c.adaChat, guid: "nope", part: 0, kind: "love", emoji: nil, remove: false, clientID: "x5")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "not_found")
        }
        XCTAssertThrowsError(try w.react(chat: c.adaChat, guid: theirs.guid, part: 0, kind: "sticker", emoji: nil, remove: false, clientID: "x6"))
        XCTAssertTrue(rich.calls.isEmpty)
    }

    func testSendFileInChunksResumesAndConfirms() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let sender = FakeSender(f)
        let w = writes(f, startAgent(f, sender: sender))
        var payload = Data(count: 300_000)
        for i in 0..<payload.count { payload[i] = UInt8(i % 199) }
        let sha = SHA256.hex(payload)
        let begin = try w.beginFile(chat: c.benChat, name: "../../photo.jpg", size: Int64(payload.count), sha256: sha, clientID: "f-1")
        XCTAssertEqual(begin["offset"]?.int, 0)
        let first = try w.fileChunk(clientID: "f-1", offset: 0, data: payload.prefix(Media.chunkSize))
        XCTAssertEqual(first["state"]?.string, "receiving")
        // A reconnect asks again and resumes where it left off.
        XCTAssertEqual(try w.beginFile(chat: c.benChat, name: "../../photo.jpg", size: Int64(payload.count), sha256: sha, clientID: "f-1")["offset"]?.int, Int64(Media.chunkSize))
        XCTAssertThrowsError(try w.fileChunk(clientID: "f-1", offset: 0, data: Data([1])))
        let done = try w.fileChunk(clientID: "f-1", offset: Int64(Media.chunkSize), data: payload.suffix(from: Media.chunkSize))
        XCTAssertEqual(done["state"]?.string, "confirmed")
        XCTAssertEqual(done["message"]?["parts"]?[0]?["attachment"]?["name"]?.string, "photo.jpg")
        XCTAssertEqual(sender.files.count, 1)
        XCTAssertTrue(sender.files[0].1.hasPrefix(f.paths.outbox + "/f-1/"))
        // Confirmed: the staged copy is gone.
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths.outbox + "/f-1"))
        // A late duplicate final chunk answers as the first did.
        XCTAssertEqual(try w.fileChunk(clientID: "f-1", offset: 0, data: Data())["state"]?.string, "confirmed")
    }

    func testFailedTransferAnswersAtOnce() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let sender = FakeSender(f)
        sender.failFiles = true
        let w = writes(f, startAgent(f, sender: sender))
        XCTAssertTrue(f.paths.outbox.hasSuffix("/Pictures/.banterd-outbox"))
        let payload = Data("not really a jpeg".utf8)
        _ = try w.beginFile(chat: c.benChat, name: "x.jpg", size: Int64(payload.count), sha256: SHA256.hex(payload), clientID: "x-1")
        let started = Date()
        XCTAssertThrowsError(try w.fileChunk(clientID: "x-1", offset: 0, data: payload)) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "unconfirmed")
            XCTAssertEqual((e as? BanterError)?.reason, "send_failed")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testBadHashIsRejected() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let w = writes(f, startAgent(f, sender: FakeSender(f)))
        _ = try w.beginFile(chat: c.benChat, name: "a.txt", size: 3, sha256: String(repeating: "0", count: 64), clientID: "h-1")
        XCTAssertThrowsError(try w.fileChunk(clientID: "h-1", offset: 0, data: Data("abc".utf8)))
    }
}

final class NeverSender: MessageSender {
    func sendText(_ chat: ChatTarget, text: String) throws { XCTFail("sent") }
    func sendFile(_ chat: ChatTarget, path: String) throws { XCTFail("sent") }
}
